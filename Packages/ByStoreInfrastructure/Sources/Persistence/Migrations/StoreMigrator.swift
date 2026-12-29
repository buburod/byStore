@preconcurrency import CoreData
import CryptoKit
import Darwin
import Foundation
import SQLite3
@_spi(PrivateStore) import ByStoreDomain

/// The private migration journal records evidence only. It is never a second source of
/// application data; the Core Data store remains authoritative.
enum StoreMigrationPhase: String, Codable, Sendable {
    case notStarted
    case snapshotPrepared
    case migrationInProgress
    case candidateValidated
    case promotionPending
    case promotionOutcomeUnknown
    case promotionFailed
    case promotionCompleted
    case rollbackStarted
    case rollbackCompleted
    case rollbackOutcomeUnknown
    case recoveryCompleted
    case cleanupPending
    case recoveryPending
    case completed
}

struct StoreMigrationAttempt: Codable, Equatable, Sendable {
    static let formatVersion = 1

    let formatVersion: Int
    let attemptID: UUID
    let installationID: UUID
    let schemaID: UUID
    let sourceVersion: UInt32
    let destinationVersion: UInt32
    let sourceFamilyDigest: String
    var sourceStoreDigest: String?
    var sourceContentDigest: String?
    var sourceIdentityDigest: String?
    var candidateIdentityDigest: String?
    var candidateContentDigest: String?
    var lastVerifiedAuthoritativeDigest: String?
    var lastVerifiedAuthoritativeVersion: UInt32?
    var recoveryPhase: String?
    var phase: StoreMigrationPhase
    var snapshotName: String?
    var snapshotDigest: String?
    var candidateName: String?
    var candidateDigest: String?
    var recreation: DatabaseRecreationIntent?

    init(
        attemptID: UUID,
        installationID: UUID,
        schemaID: UUID,
        sourceVersion: UInt32,
        destinationVersion: UInt32,
        sourceFamilyDigest: String,
        sourceStoreDigest: String? = nil,
        sourceContentDigest: String? = nil,
        sourceIdentityDigest: String? = nil,
        candidateIdentityDigest: String? = nil,
        candidateContentDigest: String? = nil,
        lastVerifiedAuthoritativeDigest: String? = nil,
        lastVerifiedAuthoritativeVersion: UInt32? = nil,
        recoveryPhase: String? = nil,
        phase: StoreMigrationPhase = .notStarted,
        snapshotName: String? = nil,
        snapshotDigest: String? = nil,
        candidateName: String? = nil,
        candidateDigest: String? = nil
    ) {
        self.formatVersion = Self.formatVersion
        self.attemptID = attemptID
        self.installationID = installationID
        self.schemaID = schemaID
        self.sourceVersion = sourceVersion
        self.destinationVersion = destinationVersion
        self.sourceFamilyDigest = sourceFamilyDigest
        self.sourceStoreDigest = sourceStoreDigest
        self.sourceContentDigest = sourceContentDigest
        self.sourceIdentityDigest = sourceIdentityDigest
        self.candidateIdentityDigest = candidateIdentityDigest
        self.candidateContentDigest = candidateContentDigest
        self.lastVerifiedAuthoritativeDigest = lastVerifiedAuthoritativeDigest
        self.lastVerifiedAuthoritativeVersion = lastVerifiedAuthoritativeVersion
        self.recoveryPhase = recoveryPhase
        self.phase = phase
        self.snapshotName = snapshotName
        self.snapshotDigest = snapshotDigest
        self.candidateName = candidateName
        self.candidateDigest = candidateDigest
    }
}

/// Durable M17 approval for this exact private recovery image. The setting is a request;
/// only the verified and armed intent can be applied by the next exclusive app writer.
struct DatabaseRecreationIntent: Codable, Equatable, Sendable {
    let revision: UInt64
    let requestRevision: UInt64
    let operationID: UUID
    let attemptID: UUID
    let requestID: UUID
    let expiresAt: Date
}

struct StoreMigrationSnapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let attemptID: UUID
    let fileURL: URL
    let digest: String
    let sourceSchemaID: UUID
    let sourceVersion: UInt32
    let installationID: UUID

    var description: String { "StoreMigrationSnapshot(<redacted>)" }
    var debugDescription: String { description }
}

enum StoreMigrationInspection: Equatable {
    case uninitialized
    case compatible(modelVersionHash: String)
    case versionMismatch(actualVersion: UInt32)
    case incompatible
}

enum StoreMigrationStepKind: Sendable {
    case additive
    case semantic
}

/// A future schema route must provide exact models, deterministic transformations and validation.
/// No historical route is registered until its real model and fixture exist.
protocol StoreMigrationStep {
    var sourceVersion: UInt32 { get }
    var destinationVersion: UInt32 { get }
    var kind: StoreMigrationStepKind { get }
    var sourceModel: NSManagedObjectModel { get }
    var destinationModel: NSManagedObjectModel { get }

    func validatePreconditions(
        sourceURL: URL,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        sourceVersion: UInt32
    ) throws
    func createCandidate(from sourceURL: URL, at candidateURL: URL, model: NSManagedObjectModel) throws
    func validate(
        candidateURL: URL,
        model: NSManagedObjectModel,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        destinationVersion: UInt32
    ) throws
}

struct StoreMigrationRouteRegistry {
    let steps: [any StoreMigrationStep]

    init(steps: [any StoreMigrationStep] = []) throws {
        var edges = Set<String>()
        for step in steps {
            let sourceHashes = step.sourceModel.entityVersionHashesByName
            let destinationHashes = step.destinationModel.entityVersionHashesByName
            guard step.sourceVersion > 0,
                  step.destinationVersion > step.sourceVersion,
                  !sourceHashes.isEmpty,
                  !destinationHashes.isEmpty,
                  edges.insert("\(step.sourceVersion):\(step.destinationVersion)").inserted else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
        }
        self.steps = steps.sorted {
            if $0.sourceVersion != $1.sourceVersion { return $0.sourceVersion < $1.sourceVersion }
            return $0.destinationVersion < $1.destinationVersion
        }
    }

    func route(from sourceVersion: UInt32, to destinationVersion: UInt32) -> [any StoreMigrationStep]? {
        guard sourceVersion > 0, destinationVersion > sourceVersion else { return nil }
        var pending: [(version: UInt32, steps: [any StoreMigrationStep])] = [(sourceVersion, [])]
        var visited: Set<UInt32> = [sourceVersion]
        while !pending.isEmpty {
            let current = pending.removeFirst()
            for step in steps where step.sourceVersion == current.version {
                let path = current.steps + [step]
                if step.destinationVersion == destinationVersion { return path }
                if step.destinationVersion < destinationVersion, visited.insert(step.destinationVersion).inserted {
                    pending.append((step.destinationVersion, path))
                }
            }
        }
        return nil
    }
}

enum StoreMigrationError: Error, Equatable {
    case lockUnavailable
    case activeStoreCoordinator
    case corruptStore
    case incompatibleStore
    case unsupportedRoute(source: UInt32, destination: UInt32)
    case invalidSnapshot
    case snapshotFailure
    case invalidMigrationEvidence
    case recoveryRequired
    case completionEvidenceUnavailable
    case cancelled
    case injectedFailure(StoreMigrationFaultPoint)
}

enum StoreWriterUpgradeResult: Equatable, Sendable {
    case notRequired
    case completed
    case pending(sourceVersion: UInt32)
}

enum StoreMigrationStartupRecovery: Equatable, Sendable {
    case noAttempt
    case recoveredNoOp(attemptID: UUID)
    case alreadyCompleted(attemptID: UUID)
    case recoveryRequired(attemptID: UUID, sourceVersion: UInt32)
}

enum StoreMigrationPromotionResult: Equatable, Sendable {
    case promoted(attemptID: UUID)
    case reconciled(attemptID: UUID)
    case promotedAwaitingEvidence(attemptID: UUID)
}

enum StoreMigrationFaultPoint: String, Hashable, Sendable {
    case snapshotCreation
    case snapshotValidation
    case candidatePreparation
    case candidateValidation
    case beforePromotion
    case promotionCallFailure
    case afterPromotion
    case beforeCompletionEvidence
    case duringCompletionEvidence
    case duringRollback
    case afterRollbackCompletion
    case recoveryCleanup
    case writerUpgradeAfterSnapshot
    case writerUpgradeBeforeIntent
    case writerUpgradeAfterIntent
    case writerUpgradeBeforeMarker
    case writerUpgradeAfterMarker
    case writerUpgradeDuringRestart
    case writerUpgradeBeforeCompletion
}

/// Explicit, per-call fault plan for deterministic integration tests. Production callers use
/// `.none`; migration behavior never depends on DEBUG configuration or global mutable state.
struct StoreMigrationFaultPlan: Sendable {
    static let none = StoreMigrationFaultPlan(point: nil)
    let point: StoreMigrationFaultPoint?
    let afterReplacement: (@Sendable (URL) throws -> Void)?

    init(
        point: StoreMigrationFaultPoint?,
        afterReplacement: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.point = point
        self.afterReplacement = afterReplacement
    }

    func check(_ point: StoreMigrationFaultPoint) throws {
        if self.point == point { throw StoreMigrationError.injectedFailure(point) }
    }
}

enum StoreMigrationCleanupResult: Equatable, Sendable {
    case removedSnapshot(attemptID: UUID)
    case alreadyCleaned(attemptID: UUID)
}

/// A cross-process startup lock. M17's app-only writer flag remains the authority boundary;
/// this lock also serializes cooperating processes before Core Data opens the store.
final class StoreMigrationAuthority: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private let registry: StoreMigrationAuthorityRegistry
    let rootURL: URL

    fileprivate init(registry: StoreMigrationAuthorityRegistry, rootURL: URL) {
        self.registry = registry
        self.rootURL = rootURL.standardizedFileURL
    }

    var isHeld: Bool {
        lock.lock()
        let isOpen = !closed
        lock.unlock()
        return isOpen && registry.isHeld(for: rootURL)
    }

    /// Keep the cross-process lock through an admitted Vault/File effect even if the store
    /// coordinator is deallocated while that effect is running.
    func retainForResourceAdmission() throws -> StoreMigrationAuthority {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw StoreMigrationError.lockUnavailable }
        return try registry.acquire(for: rootURL, as: .retainedResource)
    }

    func close() {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        registry.release(rootURL)
    }

    deinit { close() }
}

/// One OS lock is shared by store actors in this process. Independent processes still contend
/// on the same nonblocking flock. The final local lease releases the descriptor only after all
/// attached coordinators have relinquished their authority.
fileprivate final class StoreMigrationAuthorityRegistry: @unchecked Sendable {
    static let shared = StoreMigrationAuthorityRegistry()

    enum Use { case sharedCoordinator, applicationWriter, retainedResource }

    private struct Entry {
        let descriptor: Int32
        let device: dev_t
        let inode: ino_t
        var leases: Int
        let hasApplicationWriter: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func acquire(for rootURL: URL, as use: Use) throws -> StoreMigrationAuthority {
        let normalized = rootURL.standardizedFileURL
        let path = normalized.path
        lock.lock()
        defer { lock.unlock() }

        let rootFD = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard rootFD >= 0 else { throw StoreMigrationError.lockUnavailable }
        defer { _ = Darwin.close(rootFD) }

        var rootMetadata = stat()
        guard fstat(rootFD, &rootMetadata) == 0,
              (rootMetadata.st_mode & S_IFMT) == S_IFDIR,
              rootMetadata.st_uid == geteuid(),
              (rootMetadata.st_mode & 0o077) == 0 else {
            throw StoreMigrationError.lockUnavailable
        }

        if var entry = entries[path] {
            // Production bootstrap admits one coordinator, including while its identity is
            // being discovered. A borrowed Vault/File effect may retain the same OS lease.
            guard entry.device == rootMetadata.st_dev,
                  entry.inode == rootMetadata.st_ino,
                  use == .retainedResource || (use == .sharedCoordinator && !entry.hasApplicationWriter) else {
                throw StoreMigrationError.lockUnavailable
            }
            entry.leases += 1
            entries[path] = entry
            return StoreMigrationAuthority(registry: self, rootURL: normalized)
        }

        guard use != .retainedResource else { throw StoreMigrationError.lockUnavailable }
        let descriptor = openat(
            rootFD,
            "ByStore.migration.lock",
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            mode_t(0o600)
        )
        guard descriptor >= 0 else { throw StoreMigrationError.lockUnavailable }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o077) == 0 else {
            _ = Darwin.close(descriptor)
            throw StoreMigrationError.lockUnavailable
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            _ = Darwin.close(descriptor)
            throw StoreMigrationError.lockUnavailable
        }
        entries[path] = Entry(
            descriptor: descriptor,
            device: rootMetadata.st_dev,
            inode: rootMetadata.st_ino,
            leases: 1,
            hasApplicationWriter: use == .applicationWriter
        )
        return StoreMigrationAuthority(registry: self, rootURL: normalized)
    }

    func isHeld(for rootURL: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (entries[rootURL.standardizedFileURL.path]?.leases ?? 0) > 0
    }

    func release(_ rootURL: URL) {
        lock.lock()
        let path = rootURL.standardizedFileURL.path
        guard var entry = entries[path], entry.leases > 0 else {
            lock.unlock()
            return
        }
        entry.leases -= 1
        if entry.leases == 0 {
            entries.removeValue(forKey: path)
            _ = flock(entry.descriptor, LOCK_UN)
            _ = Darwin.close(entry.descriptor)
        } else {
            entries[path] = entry
        }
        lock.unlock()
    }
}

/// The file lock is shared by cooperating local store actors. Track opening and attached
/// coordinators here so replacement and recovery cannot race a local writer admission.
final class StoreMigrationCoordinatorRegistry: @unchecked Sendable {
    static let shared = StoreMigrationCoordinatorRegistry()

    private let lock = NSLock()
    private var openedStoreCounts: [String: Int] = [:]
    private var exclusiveMigrations: Set<String> = []
    private var retainedAuthorities: [String: [StoreMigrationAuthority]] = [:]

    func admitOpenCoordinator(for storeURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let path = storeURL.standardizedFileURL.path
        guard !exclusiveMigrations.contains(path) else { throw StoreMigrationError.lockUnavailable }
        openedStoreCounts[path, default: 0] += 1
    }

    func unregisterOpenCoordinator(for storeURL: URL) {
        lock.lock()
        let path = storeURL.standardizedFileURL.path
        if let count = openedStoreCounts[path], count > 1 {
            openedStoreCounts[path] = count - 1
        } else {
            openedStoreCounts.removeValue(forKey: path)
        }
        lock.unlock()
    }

    func retainAuthorityUntilProcessExit(_ authority: StoreMigrationAuthority, for storeURL: URL) {
        lock.lock()
        let path = storeURL.standardizedFileURL.path
        // The failed coordinator was admitted before ownership transferred. Retain its
        // authority even if another same-process coordinator later closes first.
        retainedAuthorities[path, default: []].append(authority)
        lock.unlock()
    }

    func beginExclusiveMigration(for storeURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let path = storeURL.standardizedFileURL.path
        guard openedStoreCounts[path] == nil else { throw StoreMigrationError.activeStoreCoordinator }
        guard exclusiveMigrations.insert(path).inserted else { throw StoreMigrationError.lockUnavailable }
    }

    func endExclusiveMigration(for storeURL: URL) {
        lock.lock()
        exclusiveMigrations.remove(storeURL.standardizedFileURL.path)
        lock.unlock()
    }
}

/// Core Data / SQLite implementation for the independent M17 store. The only production
/// model currently present is ByStorePrivateStoreV1, so its route table is intentionally empty.
enum StoreMigrator {
    private static let recreationJournalLock = NSLock()
    static let storeFileName = "ByStore.sqlite"
    static let stateFileName = "ByStore.migration-state.json"
    static let snapshotDirectoryName = "ByStore.migrations"
    static let currentModelIdentifier = "ByStorePrivateStoreV1"
    static let maximumBusySteps = 256
    static let currentSchemaVersion: UInt32 = 1

    /// Advances the writer protocol under the existing exclusive authority. Each adjacent
    /// step keeps the Core Data model and application records and verifies the protected
    /// snapshot before accepting the new durable marker.
    static func upgradeWriterProtocol(
        storeURL: URL,
        migrationDirectoryURL: URL,
        schema: StoreSchema,
        installationID: InstallationID,
        model: NSManagedObjectModel,
        authority: StoreMigrationAuthority,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> StoreWriterUpgradeResult {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: storeURL)
        guard PrivateStore.supportsRecoveryProtocol(schema.version) else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return .notRequired }

        let identity = try privateStoreIdentity(at: storeURL, model: model)
        guard identity.installationID == installationID.rawValue,
              identity.schemaID == schema.id.rawValue,
              identity.schemaVersion <= schema.version,
              identity.schemaVersion >= currentSchemaVersion else {
            throw StoreMigrationError.invalidSnapshot
        }
        guard schema.canRead(version: identity.schemaVersion) else {
            return .pending(sourceVersion: identity.schemaVersion)
        }
        if case .recoveryRequired(_, let sourceVersion) = try reconcilePreservationSnapshotBeforeUpgrade(
            storeURL: storeURL, migrationDirectoryURL: migrationDirectoryURL, schema: schema,
            storedVersion: identity.schemaVersion, installationID: installationID, model: model, authority: authority
        ) {
            return .pending(sourceVersion: sourceVersion)
        }
        if identity.schemaVersion == schema.version {
            return try upgradeAdjacentWriterProtocol(
                from: schema.version - 1, storeURL: storeURL, migrationDirectoryURL: migrationDirectoryURL,
                schema: schema, installationID: installationID, model: model, authority: authority,
                faults: faults
            )
        }

        var result: StoreWriterUpgradeResult = .notRequired
        var version = identity.schemaVersion

        // A save can durably promote the marker before the migration intent is marked complete.
        // Finish that exact adjacent attempt before planning the next step (including a completed
        // V3->V4 marker whose process stopped before writing its completion receipt).
        if let attempt = try readAttempt(under: migrationDirectoryURL),
           attempt.phase != .completed,
           attempt.destinationVersion == version,
           attempt.sourceVersion + 1 == attempt.destinationVersion {
            let destination = try StoreSchema(id: schema.id, version: version, minimumReadableVersion: 1)
            result = try upgradeAdjacentWriterProtocol(
                from: attempt.sourceVersion, storeURL: storeURL, migrationDirectoryURL: migrationDirectoryURL,
                schema: destination, installationID: installationID, model: model, authority: authority,
                faults: faults
            )
            if case .pending = result { return result }
        }

        while version < schema.version {
            let destinationVersion = version + 1
            let destination = try StoreSchema(
                id: schema.id, version: destinationVersion, minimumReadableVersion: 1
            )
            result = try upgradeAdjacentWriterProtocol(
                from: version, storeURL: storeURL, migrationDirectoryURL: migrationDirectoryURL,
                schema: destination, installationID: installationID, model: model, authority: authority,
                faults: faults
            )
            if case .pending = result { return result }
            let promoted = try privateStoreIdentity(at: storeURL, model: model)
            guard promoted.schemaVersion == destinationVersion else {
                return .pending(sourceVersion: version)
            }
            version = destinationVersion
        }

        return result
    }

    private static func upgradeAdjacentWriterProtocol(
        from sourceVersion: UInt32,
        storeURL: URL,
        migrationDirectoryURL: URL,
        schema: StoreSchema,
        installationID: InstallationID,
        model: NSManagedObjectModel,
        authority: StoreMigrationAuthority,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> StoreWriterUpgradeResult {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: storeURL)
        let destinationVersion = schema.version
        let recoveryPhase = "writer-protocol-v\(sourceVersion)-v\(destinationVersion)"
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return .notRequired }

        let coordinators = StoreMigrationCoordinatorRegistry.shared
        try coordinators.beginExclusiveMigration(for: storeURL)
        defer { coordinators.endExclusiveMigration(for: storeURL) }

        let identity = try privateStoreIdentity(at: storeURL, model: model)
        guard identity.installationID == installationID.rawValue,
              identity.schemaID == schema.id.rawValue,
              identity.schemaVersion == sourceVersion || identity.schemaVersion == destinationVersion else {
            throw StoreMigrationError.invalidSnapshot
        }
        var attempt = try readAttempt(under: migrationDirectoryURL)
        let isWriterAttempt = attempt.map {
            $0.sourceVersion == sourceVersion && $0.destinationVersion == destinationVersion
                && $0.schemaID == schema.id.rawValue
                && $0.installationID == installationID.rawValue
                && ($0.recoveryPhase?.hasPrefix(recoveryPhase + "-") == true)
        } ?? false
        if let attempt, attempt.phase != .completed, !isWriterAttempt {
            return .pending(sourceVersion: attempt.sourceVersion)
        }

        if identity.schemaVersion == destinationVersion {
            guard isWriterAttempt, var completed = attempt,
                  completed.phase != .completed else { return .notRequired }
            guard (completed.phase == .migrationInProgress && completed.recoveryPhase == "\(recoveryPhase)-intent")
                    || (completed.phase == .promotionCompleted && completed.recoveryPhase == "\(recoveryPhase)-verified") else {
                return .pending(sourceVersion: sourceVersion)
            }
            try faults.check(.writerUpgradeDuringRestart)
            guard let name = completed.snapshotName,
                  let snapshotDigest = completed.snapshotDigest,
                  let sourceContent = completed.sourceContentDigest,
                  name == "snapshot-\(completed.attemptID.uuidString.lowercased()).sqlite",
                  snapshotDigest == completed.sourceFamilyDigest else {
                return .pending(sourceVersion: sourceVersion)
            }
            let sourceSchema = try StoreSchema(id: schema.id, version: sourceVersion, minimumReadableVersion: 1)
            let snapshot = StoreMigrationSnapshot(
                attemptID: completed.attemptID,
                fileURL: migrationDirectoryURL.appendingPathComponent(name, isDirectory: false),
                digest: snapshotDigest,
                sourceSchemaID: schema.id.rawValue,
                sourceVersion: sourceVersion,
                installationID: installationID.rawValue
            )
            try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: model)
            guard try storeContentDigest(at: snapshot.fileURL, model: model) == sourceContent,
                  try writerTransitionContentDigest(
                    at: snapshot.fileURL, model: model,
                    sourceVersion: sourceVersion
                  ) == writerTransitionContentDigest(
                    at: storeURL, model: model,
                    sourceVersion: sourceVersion
                  ) else {
                return .pending(sourceVersion: sourceVersion)
            }
            if sourceVersion == PrivateStore.generationAdmissionWriterSchemaVersion,
               destinationVersion == PrivateStore.configurationRegistryWriterSchemaVersion,
               try configurationGenerationAdmissionDigest(at: snapshot.fileURL, model: model)
                != configurationGenerationAdmissionDigest(at: storeURL, model: model) {
                return .pending(sourceVersion: sourceVersion)
            }
            try PrivateStore.validatePersistentRowsForWriterUpgrade(
                at: storeURL, installationID: installationID, schema: schema, model: model
            )
            guard let sourceRevision = UInt64(try privateStoreIdentity(at: snapshot.fileURL, model: model).revisionValue) else {
                return .pending(sourceVersion: sourceVersion)
            }
            let (expectedRevision, overflow) = sourceRevision.addingReportingOverflow(1)
            guard !overflow,
                  UInt64(identity.revisionValue) == expectedRevision else { return .pending(sourceVersion: sourceVersion) }
            completed.phase = .promotionCompleted
            completed.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
            completed.lastVerifiedAuthoritativeVersion = destinationVersion
            completed.recoveryPhase = "\(recoveryPhase)-verified"
            try writeAttempt(completed, under: migrationDirectoryURL)
            try faults.check(.writerUpgradeBeforeCompletion)
            completed.phase = .completed
            completed.recoveryPhase = "\(recoveryPhase)-completed"
            try writeAttempt(completed, under: migrationDirectoryURL)
            return .completed
        }

        guard schema.canRead(version: sourceVersion) else { return .pending(sourceVersion: sourceVersion) }
        if let existing = attempt, existing.phase == .completed {
            attempt = nil
        }
        var current = attempt
        if !isWriterAttempt || current == nil {
            try PrivateStore.validatePersistentRowsForWriterUpgrade(
                at: storeURL,
                installationID: installationID,
                schema: try StoreSchema(id: schema.id, version: sourceVersion, minimumReadableVersion: 1),
                model: model
            )
            let sourceSchema = try StoreSchema(id: schema.id, version: sourceVersion, minimumReadableVersion: 1)
            _ = try createProtectedSnapshot(
                of: storeURL,
                under: migrationDirectoryURL,
                installationID: installationID,
                schema: sourceSchema,
                model: model,
                authority: authority,
                destinationVersion: destinationVersion,
                initialRecoveryPhase: "\(recoveryPhase)-snapshot",
                faults: faults
            )
            try faults.check(.writerUpgradeAfterSnapshot)
            current = try readAttempt(under: migrationDirectoryURL)
        }

        guard var intent = current,
              intent.sourceVersion == sourceVersion, intent.destinationVersion == destinationVersion,
              intent.schemaID == schema.id.rawValue,
              intent.installationID == installationID.rawValue,
              let snapshotName = intent.snapshotName,
              let snapshotDigest = intent.snapshotDigest else {
            return .pending(sourceVersion: sourceVersion)
        }
        if intent.phase == .snapshotPrepared {
            try faults.check(.writerUpgradeBeforeIntent)
            intent.phase = .migrationInProgress
            intent.recoveryPhase = "\(recoveryPhase)-intent"
            try writeAttempt(intent, under: migrationDirectoryURL)
            try faults.check(.writerUpgradeAfterIntent)
        } else if intent.phase != .migrationInProgress || intent.recoveryPhase != "\(recoveryPhase)-intent" {
            return .pending(sourceVersion: sourceVersion)
        }

        let snapshotURL = migrationDirectoryURL.appendingPathComponent(snapshotName, isDirectory: false)
        let sourceSchema = try StoreSchema(id: schema.id, version: sourceVersion, minimumReadableVersion: 1)
        let snapshot = StoreMigrationSnapshot(
            attemptID: intent.attemptID,
            fileURL: snapshotURL,
            digest: snapshotDigest,
            sourceSchemaID: schema.id.rawValue,
            sourceVersion: sourceVersion,
            installationID: installationID.rawValue
        )
        try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: model)
        guard let sourceContent = intent.sourceContentDigest,
              try storeContentDigest(at: snapshotURL, model: model) == sourceContent,
              try storeContentDigest(at: storeURL, model: model) == sourceContent,
              try identityDigest(identity) == intent.sourceIdentityDigest else {
            return .pending(sourceVersion: sourceVersion)
        }
        if try privateStoreIdentity(at: storeURL, model: model).schemaVersion == sourceVersion {
            try faults.check(.writerUpgradeBeforeMarker)
            try PrivateStore.applyWriterProtocolVersion(
                at: storeURL,
                installationID: installationID,
                schemaID: schema.id,
                sourceVersion: sourceVersion,
                destinationVersion: destinationVersion,
                model: model
            )
            try setProtection(at: storeURL, directory: false)
            try synchronizeFile(storeURL)
            try verifySQLiteIntegrity(at: storeURL)
            try faults.check(.writerUpgradeAfterMarker)
        }
        let live = try privateStoreIdentity(at: storeURL, model: model)
        let snapshotIdentity = try privateStoreIdentity(at: snapshotURL, model: model)
        guard let sourceRevision = UInt64(snapshotIdentity.revisionValue) else {
            return .pending(sourceVersion: sourceVersion)
        }
        let (expectedRevision, overflow) = sourceRevision.addingReportingOverflow(1)
        guard !overflow, live.schemaVersion == destinationVersion,
              live.installationID == installationID.rawValue,
              live.schemaID == schema.id.rawValue,
              UInt64(live.revisionValue) == expectedRevision,
              try storeContentDigest(at: snapshotURL, model: model) == sourceContent,
              try writerTransitionContentDigest(
                at: storeURL, model: model, sourceVersion: sourceVersion
              ) == writerTransitionContentDigest(
                at: snapshotURL, model: model, sourceVersion: sourceVersion
              ) else {
            return .pending(sourceVersion: sourceVersion)
        }
        if sourceVersion == PrivateStore.generationAdmissionWriterSchemaVersion,
           destinationVersion == PrivateStore.configurationRegistryWriterSchemaVersion,
           try configurationGenerationAdmissionDigest(at: snapshotURL, model: model)
            != configurationGenerationAdmissionDigest(at: storeURL, model: model) {
            return .pending(sourceVersion: sourceVersion)
        }
        try PrivateStore.validatePersistentRowsForWriterUpgrade(
            at: storeURL, installationID: installationID, schema: schema, model: model
        )
        try faults.check(.writerUpgradeBeforeCompletion)
        intent.phase = .promotionCompleted
        intent.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
        intent.lastVerifiedAuthoritativeVersion = destinationVersion
        intent.recoveryPhase = "\(recoveryPhase)-verified"
        try writeAttempt(intent, under: migrationDirectoryURL)
        intent.phase = .completed
        intent.recoveryPhase = "\(recoveryPhase)-completed"
        try writeAttempt(intent, under: migrationDirectoryURL)
        return .completed
    }

    static func acquireExclusiveAuthority(in rootURL: URL) throws -> StoreMigrationAuthority {
        try StoreMigrationAuthorityRegistry.shared.acquire(for: rootURL, as: .sharedCoordinator)
    }

    static func acquireApplicationAuthority(in rootURL: URL) throws -> StoreMigrationAuthority {
        try StoreMigrationAuthorityRegistry.shared.acquire(for: rootURL, as: .applicationWriter)
    }

    private static func validateAuthority(
        _ authority: StoreMigrationAuthority,
        migrationDirectory: URL,
        store: URL? = nil
    ) throws {
        let root = authority.rootURL
        guard authority.isHeld,
              migrationDirectory.standardizedFileURL.path == root.appendingPathComponent(snapshotDirectoryName).path,
              store.map({ $0.standardizedFileURL.path == root.appendingPathComponent(storeFileName).path }) ?? true else {
            throw StoreMigrationError.lockUnavailable
        }
    }

    /// Discover an existing installation under the same authority that will open the writer.
    /// Missing primary storage with surviving private state is an incomplete installation.
    static func applicationStoreIdentity(
        authority: StoreMigrationAuthority, model: NSManagedObjectModel
    ) throws -> (schema: StoreSchemaID, installation: InstallationID)? {
        let root = authority.rootURL
        let storeURL = root.appendingPathComponent(storeFileName, isDirectory: false)
        let migrations = root.appendingPathComponent(snapshotDirectoryName, isDirectory: true)
        try validateAuthority(authority, migrationDirectory: migrations, store: storeURL)
        if try startupEntryExists(storeURL) {
            let identity = try privateStoreIdentity(at: storeURL, model: model)
            return (StoreSchemaID(rawValue: identity.schemaID), InstallationID(identity.installationID))
        }
        let remnants = [
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm"),
            migrations,
            root.appendingPathComponent("ProtectedFiles", isDirectory: true)
        ]
        for entry in remnants where try startupEntryExists(entry) {
            throw StoreMigrationError.corruptStore
        }
        return nil
    }

    private static func startupEntryExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw StoreMigrationError.lockUnavailable }
        return false
    }

    static func inspect(
        storeURL: URL,
        schema: StoreSchema,
        installationID: InstallationID,
        model: NSManagedObjectModel
    ) throws -> StoreMigrationInspection {
        let fileManager = FileManager.default
        let exists = fileManager.fileExists(atPath: storeURL.path)
        let hasSidecar = ["-wal", "-shm"].contains { fileManager.fileExists(atPath: storeURL.path + $0) }
        guard exists || !hasSidecar else { throw StoreMigrationError.corruptStore }
        guard exists else { return .uninitialized }
        try validatePrivateRegularFile(storeURL)

        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: nil
        )
        guard modelMatchesStoreMetadata(model, metadata: metadata) else {
            return .incompatible
        }
        let identity = try privateStoreIdentity(at: storeURL, model: model)
        guard identity.installationID == installationID.rawValue else {
            throw StoreMigrationError.corruptStore
        }
        guard identity.schemaID == schema.id.rawValue else {
            return .incompatible
        }
        guard identity.schemaVersion == schema.version else {
            return .versionMismatch(actualVersion: identity.schemaVersion)
        }
        let hash = model.entityVersionHashesByName.keys.sorted().compactMap { name -> String? in
            guard let value = model.entityVersionHashesByName[name] else { return nil }
            return "\(name)=\(value.base64EncodedString())"
        }.joined(separator: "|")
        guard !hash.isEmpty, schema.version > 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        return .compatible(modelVersionHash: Self.digest(Data(hash.utf8)))
    }

    static func routeExists(from sourceVersion: UInt32, to destinationVersion: UInt32) -> Bool {
        // No real historical model or registered transition exists yet. This is deliberately
        // explicit so a version mismatch cannot fall through to inferred Core Data migration.
        sourceVersion == destinationVersion && sourceVersion == currentSchemaVersion
    }

    static func routeExists(
        from sourceVersion: UInt32,
        to destinationVersion: UInt32,
        registry: StoreMigrationRouteRegistry
    ) -> Bool {
        routeExists(from: sourceVersion, to: destinationVersion)
            || registry.route(from: sourceVersion, to: destinationVersion) != nil
    }

    static func createProtectedSnapshot(
        of sourceURL: URL,
        under migrationDirectoryURL: URL,
        installationID: InstallationID,
        schema: StoreSchema,
        model: NSManagedObjectModel,
        authority: StoreMigrationAuthority,
        destinationVersion: UInt32? = nil,
        initialRecoveryPhase: String? = nil,
        faults: StoreMigrationFaultPlan = .none,
        recreation: DatabaseRecreationIntent? = nil
    ) throws -> StoreMigrationSnapshot {
        if recreation != nil {
            try validateRecreationAuthority(authority, directory: migrationDirectoryURL, store: sourceURL)
        } else {
            try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: sourceURL)
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: migrationDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [FileAttributeKey.posixPermissions: 0o700]
        )
        try validatePrivateDirectory(migrationDirectoryURL)
        try setProtection(at: migrationDirectoryURL, directory: true)
        try validatePrivateDirectory(migrationDirectoryURL)

        let attemptID = UUID()
        let snapshotURL = migrationDirectoryURL.appendingPathComponent(
            "snapshot-\(attemptID.uuidString.lowercased()).sqlite",
            isDirectory: false
        )
        let sourceIdentity = try privateStoreIdentity(at: sourceURL, model: model)
        guard sourceIdentity.schemaID == schema.id.rawValue,
              sourceIdentity.schemaVersion == schema.version,
              sourceIdentity.installationID == installationID.rawValue,
              recreation.map({ String($0.revision) == sourceIdentity.revisionValue }) ?? true else {
            throw StoreMigrationError.invalidSnapshot
        }
        try faults.check(.snapshotCreation)
        try sqliteBackup(sourceURL: sourceURL, destinationURL: snapshotURL,
                         maximumBytes: recreation == nil ? nil : DiagnosticExport.maximumByteCount)
        var durableEvidenceMayExist = false
        do {
            try setProtection(at: snapshotURL, directory: false)
            try synchronizeFile(snapshotURL)
            try verifySQLiteIntegrity(at: snapshotURL)
            let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: snapshotURL,
                options: nil
            )
            guard modelMatchesStoreMetadata(model, metadata: metadata) else {
                throw StoreMigrationError.invalidSnapshot
            }
            let snapshotIdentity = try privateStoreIdentity(at: snapshotURL, model: model)
            guard snapshotIdentity == sourceIdentity else { throw StoreMigrationError.invalidSnapshot }
            try faults.check(.snapshotValidation)
            let snapshotDigest = try fileDigest(snapshotURL)
            let sourceContentDigest = try storeContentDigest(at: sourceURL, model: model)
            let snapshotContentDigest = try storeContentDigest(at: snapshotURL, model: model)
            guard sourceContentDigest == snapshotContentDigest else {
                throw StoreMigrationError.invalidSnapshot
            }
            var record = StoreMigrationAttempt(
                attemptID: attemptID,
                installationID: installationID.rawValue,
                schemaID: schema.id.rawValue,
                sourceVersion: schema.version,
                destinationVersion: destinationVersion ?? schema.version,
                sourceFamilyDigest: snapshotDigest,
                sourceStoreDigest: try fileDigest(sourceURL),
                sourceContentDigest: snapshotContentDigest,
                sourceIdentityDigest: try identityDigest(sourceIdentity),
                recoveryPhase: initialRecoveryPhase,
                phase: .snapshotPrepared,
                snapshotName: snapshotURL.lastPathComponent,
                snapshotDigest: snapshotDigest
            )
            record.recreation = recreation
            durableEvidenceMayExist = true
            try writeAttempt(record, under: migrationDirectoryURL)
            guard let snapshotDigest = record.snapshotDigest else { throw StoreMigrationError.invalidMigrationEvidence }
            return StoreMigrationSnapshot(
                attemptID: attemptID,
                fileURL: snapshotURL,
                digest: snapshotDigest,
                sourceSchemaID: schema.id.rawValue,
                sourceVersion: schema.version,
                installationID: installationID.rawValue
            )
        } catch {
            // The authoritative database and its WAL remain untouched. A partial snapshot is
            // never promoted. Once the durable state write begins, retain the exact snapshot
            // because a failed fsync may still have left a recoverable evidence record.
            if !durableEvidenceMayExist { try? fileManager.removeItem(at: snapshotURL) }
            throw error
        }
    }

    static func reviewRecreation(
        _ request: DatabaseMaintenanceRequest, requestRevision: UInt64, authority: StoreMigrationAuthority
    ) throws -> DatabaseRecreationReview {
        recreationJournalLock.lock()
        defer { recreationJournalLock.unlock() }
        let revision = request.revision
        let directory = recreationDirectory(authority)
        let source = authority.rootURL.appendingPathComponent(storeFileName)
        try validateRecreationAuthority(authority, directory: directory, store: source)
        let prior = try readAttempt(under: directory)
        if let prior {
            // An armed or ambiguous reset stays bound to its retained evidence.
            guard prior.phase == .snapshotPrepared || prior.phase == .completed
                    || prior.phase == .promotionFailed || prior.phase == .promotionOutcomeUnknown,
                  let previousRequest = prior.recreation?.requestRevision,
                  prior.phase == .snapshotPrepared || requestRevision > previousRequest else {
                throw StoreMigrationError.recoveryRequired
            }
            if prior.phase != .snapshotPrepared {
                try archiveRecreationReceipt(prior, under: directory)
            }
        }
        let schema = try StoreSchema(id: revision.schemaID, version: revision.schemaVersion,
                                     minimumReadableVersion: revision.schemaVersion)
        guard let requestID = request.operation.requestID else { throw StoreMigrationError.invalidMigrationEvidence }
        let intent = DatabaseRecreationIntent(revision: revision.value, requestRevision: requestRevision,
            operationID: request.operation.operationID.rawValue, attemptID: request.operation.attemptID.rawValue,
            requestID: requestID.rawValue, expiresAt: request.context.deadline.instant)
        let snapshot = try createProtectedSnapshot(of: source, under: directory,
            installationID: revision.scope.installationID, schema: schema, model: PrivateStore.makeModel(),
            authority: authority, recreation: intent)
        if let prior, prior.phase == .snapshotPrepared, let name = prior.snapshotName {
            try removeSnapshot(directory.appendingPathComponent(name), under: directory)
        }
        return try DatabaseRecreationReview(request: request, imageDigest: .init(hex: snapshot.digest),
            decisionID: DecisionID(rawValue: snapshot.attemptID))
    }

    static func authorizeRecreation(
        _ review: DatabaseRecreationReview, requestRevision: UInt64, authority: StoreMigrationAuthority,
        beforeWrite: () throws -> Void
    ) throws {
        recreationJournalLock.lock()
        defer { recreationJournalLock.unlock() }
        let request = review.request
        let revision = request.revision
        let directory = recreationDirectory(authority)
        let source = authority.rootURL.appendingPathComponent(storeFileName)
        try validateRecreationAuthority(authority, directory: directory, store: source)
        guard var attempt = try readAttempt(under: directory),
              let intent = attempt.recreation, attempt.phase == .snapshotPrepared,
              attempt.attemptID == review.decision.id.rawValue,
              attempt.sourceFamilyDigest == review.imageDigest.hex,
              attempt.installationID == revision.scope.installationID.rawValue,
              attempt.schemaID == revision.schemaID.rawValue, attempt.sourceVersion == revision.schemaVersion,
              intent.revision == revision.value, intent.requestRevision == requestRevision,
              intent.operationID == request.operation.operationID.rawValue,
              intent.attemptID == request.operation.attemptID.rawValue,
              intent.requestID == request.operation.requestID?.rawValue,
              intent.expiresAt == request.context.deadline.instant else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        _ = try verifiedRecreationImage(attempt, under: directory, model: PrivateStore.makeModel())
        try beforeWrite()
        attempt.phase = .candidateValidated
        try writeAttempt(attempt, under: directory)
    }

    /// The app bootstrap calls this while holding the exclusive M17 writer authority and
    /// before admitting any Core Data coordinator. The replacement keeps every committed row.
    static func recreateAtStartup(
        authority: StoreMigrationAuthority, wallClock: () -> Date = Date.init,
        faults: StoreMigrationFaultPlan = .none
    ) throws {
        recreationJournalLock.lock()
        defer { recreationJournalLock.unlock() }
        let directory = recreationDirectory(authority)
        let store = authority.rootURL.appendingPathComponent(storeFileName)
        try validateRecreationAuthority(authority, directory: directory, store: store)
        guard var attempt = try readAttempt(under: directory),
              [.candidateValidated, .promotionPending].contains(attempt.phase) else { return }
        let coordinators = StoreMigrationCoordinatorRegistry.shared
        try coordinators.beginExclusiveMigration(for: store)
        defer { coordinators.endExclusiveMigration(for: store) }
        guard try readAttempt(under: directory) == attempt, let intent = attempt.recreation else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let model = PrivateStore.makeModel()
        let snapshot = try verifiedRecreationImage(attempt, under: directory, model: model)
        let expected = try privateStoreIdentity(at: snapshot.fileURL, model: model)
        guard let expectedContent = attempt.sourceContentDigest,
              expected.revisionValue == String(intent.revision) else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        if attempt.phase != .candidateValidated {
            // A replacement may have returned without a completion receipt. Preserve
            // exact last-good data, reconcile an observed new image, and never retry it here.
            guard sourceStoreMatches(store, expected: expected, expectedContentDigest: expectedContent, model: model) else {
                throw StoreMigrationError.recoveryRequired
            }
            let observed = try fileDigest(store)
            if observed == snapshot.digest, attempt.sourceStoreDigest != snapshot.digest {
                attempt.phase = .completed
            } else if observed == attempt.sourceStoreDigest, observed != snapshot.digest {
                attempt.phase = .promotionFailed
            } else {
                attempt.phase = .promotionOutcomeUnknown
            }
            attempt.lastVerifiedAuthoritativeDigest = observed
            attempt.lastVerifiedAuthoritativeVersion = expected.schemaVersion
            try writeAttempt(attempt, under: directory)
            return
        }
        guard intent.expiresAt > wallClock(),
              sourceStoreMatches(store, expected: expected, expectedContentDigest: expectedContent, model: model) else {
            // An expired or stale review cannot change the active store.
            attempt.phase = .promotionFailed
            try writeAttempt(attempt, under: directory)
            return
        }
        if Task.isCancelled { throw StoreMigrationError.cancelled }
        attempt.sourceStoreDigest = try fileDigest(store)
        attempt.phase = .promotionPending
        try writeAttempt(attempt, under: directory)
        try faults.check(.beforePromotion)
        guard intent.expiresAt > wallClock(), !Task.isCancelled else {
            attempt.phase = .promotionFailed
            try writeAttempt(attempt, under: directory)
            return
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.replacePersistentStore(at: store, destinationOptions: nil,
            withPersistentStoreFrom: snapshot.fileURL, sourceOptions: nil, ofType: NSSQLiteStoreType)
        try faults.check(.afterPromotion)
        try setProtection(at: store, directory: false)
        try synchronizeFile(store)
        guard sourceStoreMatches(store, expected: expected, expectedContentDigest: expectedContent, model: model) else {
            throw StoreMigrationError.recoveryRequired
        }
        attempt.lastVerifiedAuthoritativeDigest = try fileDigest(store)
        attempt.lastVerifiedAuthoritativeVersion = expected.schemaVersion
        attempt.phase = .completed
        try writeAttempt(attempt, under: directory)
    }

    private static func recreationDirectory(_ authority: StoreMigrationAuthority) -> URL {
        authority.rootURL.appendingPathComponent(snapshotDirectoryName, isDirectory: true)
            .appendingPathComponent("DatabaseRecreation", isDirectory: true)
    }

    private static func archiveRecreationReceipt(_ attempt: StoreMigrationAttempt, under directory: URL) throws {
        try validatePrivateDirectory(directory)
        let name = "recreation-\(attempt.attemptID.uuidString.lowercased()).json"
        let url = directory.appendingPathComponent(name, isDirectory: false)
        let bytes = try JSONEncoder.sorted.encode(attempt)
        if fileExistsWithoutFollowing(url) {
            try validatePrivateRegularFile(url)
            guard try fileDigest(url) == digest(bytes) else { throw StoreMigrationError.invalidMigrationEvidence }
            return
        }
        try writeAttempt(attempt, under: directory, name: name)
    }

    private static func validateRecreationAuthority(
        _ authority: StoreMigrationAuthority, directory: URL, store: URL
    ) throws {
        guard authority.isHeld, directory.standardizedFileURL == recreationDirectory(authority),
              store.standardizedFileURL == authority.rootURL.appendingPathComponent(storeFileName) else {
            throw StoreMigrationError.lockUnavailable
        }
    }

    private static func verifiedRecreationImage(
        _ attempt: StoreMigrationAttempt, under directory: URL, model: NSManagedObjectModel
    ) throws -> StoreMigrationSnapshot {
        guard attempt.sourceVersion == attempt.destinationVersion,
              let name = attempt.snapshotName, let digest = attempt.snapshotDigest else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let id = StoreSchemaID(rawValue: attempt.schemaID)
        let schema = try StoreSchema(id: id, version: attempt.sourceVersion, minimumReadableVersion: attempt.sourceVersion)
        let snapshot = StoreMigrationSnapshot(attemptID: attempt.attemptID, fileURL: directory.appendingPathComponent(name),
            digest: digest, sourceSchemaID: attempt.schemaID, sourceVersion: attempt.sourceVersion,
            installationID: attempt.installationID)
        try verifySnapshot(snapshot, schema: schema, installationID: .init(attempt.installationID), model: model)
        return snapshot
    }

    static func verifySnapshot(
        _ snapshot: StoreMigrationSnapshot,
        schema: StoreSchema,
        installationID: InstallationID,
        model: NSManagedObjectModel
    ) throws {
        try validatePrivateRegularFile(snapshot.fileURL)
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: snapshot.fileURL,
            options: nil
        )
        guard snapshot.sourceSchemaID == schema.id.rawValue,
              snapshot.sourceVersion == schema.version,
              snapshot.installationID == installationID.rawValue,
              try fileDigest(snapshot.fileURL) == snapshot.digest,
              modelMatchesStoreMetadata(model, metadata: metadata) else {
            throw StoreMigrationError.invalidSnapshot
        }
        let identity = try privateStoreIdentity(at: snapshot.fileURL, model: model)
        guard identity.schemaID == schema.id.rawValue,
              identity.schemaVersion == schema.version,
              identity.installationID == installationID.rawValue else {
            throw StoreMigrationError.invalidSnapshot
        }
        try verifySQLiteIntegrity(at: snapshot.fileURL)
    }

    static func createValidatedCandidate(
        from snapshot: StoreMigrationSnapshot,
        to destinationVersion: UInt32,
        registry: StoreMigrationRouteRegistry,
        migrationDirectoryURL: URL,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        authority: StoreMigrationAuthority,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> URL {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL)
        try validatePrivateDirectory(migrationDirectoryURL)
        guard let route = registry.route(from: snapshot.sourceVersion, to: destinationVersion),
              !route.isEmpty else {
            throw StoreMigrationError.unsupportedRoute(
                source: snapshot.sourceVersion,
                destination: destinationVersion
            )
        }
        let sourceSchema = try StoreSchema(
            id: schemaID,
            version: snapshot.sourceVersion,
            minimumReadableVersion: snapshot.sourceVersion
        )
        try verifySnapshot(
            snapshot,
            schema: sourceSchema,
            installationID: installationID,
            model: route[0].sourceModel
        )
        guard var attempt = try readAttempt(under: migrationDirectoryURL) else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        guard attempt.attemptID == snapshot.attemptID,
              attempt.installationID == installationID.rawValue,
              attempt.schemaID == schemaID.rawValue,
              attempt.sourceVersion == snapshot.sourceVersion,
              attempt.destinationVersion == destinationVersion,
              [.snapshotPrepared, .migrationInProgress, .candidateValidated].contains(attempt.phase),
              snapshot.fileURL.standardizedFileURL.deletingLastPathComponent().path == migrationDirectoryURL.standardizedFileURL.path,
              snapshot.fileURL.lastPathComponent == attempt.snapshotName,
              snapshot.digest == attempt.snapshotDigest else {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        var sourceURL = snapshot.fileURL
        var finalCandidateURL: URL?
        for (index, step) in route.enumerated() {
            if Task.isCancelled { throw StoreMigrationError.cancelled }
            guard step.sourceVersion == (index == 0 ? snapshot.sourceVersion : route[index - 1].destinationVersion) else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            let sourceIdentity = try privateStoreIdentity(at: sourceURL, model: step.sourceModel)
            guard sourceIdentity.installationID == installationID.rawValue,
                  sourceIdentity.schemaID == schemaID.rawValue,
                  sourceIdentity.schemaVersion == step.sourceVersion else {
                throw StoreMigrationError.invalidSnapshot
            }
            try step.validatePreconditions(
                sourceURL: sourceURL,
                installationID: installationID,
                schemaID: schemaID,
                sourceVersion: step.sourceVersion
            )
            attempt.phase = .migrationInProgress
            try writeAttempt(attempt, under: migrationDirectoryURL)
            let candidateURL = migrationDirectoryURL.appendingPathComponent(
                "candidate-\(snapshot.attemptID.uuidString.lowercased())-\(index + 1).sqlite",
                isDirectory: false
            )
            var candidateWasReused = false
            if fileExistsWithoutFollowing(candidateURL) {
                do {
                    guard candidateURL.lastPathComponent == attempt.candidateName,
                          try fileDigest(candidateURL) == attempt.candidateDigest,
                          try storeContentDigest(at: candidateURL, model: step.destinationModel) == attempt.candidateContentDigest else {
                        throw StoreMigrationError.invalidMigrationEvidence
                    }
                    try validateCandidate(
                        candidateURL,
                        using: step,
                        installationID: installationID,
                        schemaID: schemaID
                    )
                    candidateWasReused = true
                } catch {
                    try removeGeneratedCandidate(candidateURL, under: migrationDirectoryURL)
                }
            }
            if !candidateWasReused {
                try faults.check(.candidatePreparation)
                try step.createCandidate(from: sourceURL, at: candidateURL, model: step.destinationModel)
                try faults.check(.candidateValidation)
                try validateCandidate(
                    candidateURL,
                    using: step,
                    installationID: installationID,
                    schemaID: schemaID
                )
            }
            sourceURL = candidateURL
            finalCandidateURL = candidateURL
            attempt.candidateName = candidateURL.lastPathComponent
            attempt.candidateDigest = try fileDigest(candidateURL)
            attempt.candidateIdentityDigest = try identityDigest(
                privateStoreIdentity(at: candidateURL, model: step.destinationModel)
            )
            attempt.candidateContentDigest = try storeContentDigest(at: candidateURL, model: step.destinationModel)
            attempt.phase = .candidateValidated
            try writeAttempt(attempt, under: migrationDirectoryURL)
        }
        guard let finalCandidateURL else { throw StoreMigrationError.invalidMigrationEvidence }
        return finalCandidateURL
    }

    private static func validateCandidate(
        _ candidateURL: URL,
        using step: any StoreMigrationStep,
        installationID: InstallationID,
        schemaID: StoreSchemaID
    ) throws {
        try validatePrivateRegularEntry(candidateURL)
        try setProtection(at: candidateURL, directory: false)
        try validatePrivateRegularFile(candidateURL)
        try step.validate(
            candidateURL: candidateURL,
            model: step.destinationModel,
            installationID: installationID,
            schemaID: schemaID,
            destinationVersion: step.destinationVersion
        )
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: candidateURL,
            options: nil
        )
        guard modelMatchesStoreMetadata(step.destinationModel, metadata: metadata) else {
            throw StoreMigrationError.invalidSnapshot
        }
        let identity = try privateStoreIdentity(at: candidateURL, model: step.destinationModel)
        guard identity.installationID == installationID.rawValue,
              identity.schemaID == schemaID.rawValue,
              identity.schemaVersion == step.destinationVersion else {
            throw StoreMigrationError.invalidSnapshot
        }
        try verifySQLiteIntegrity(at: candidateURL)
        try synchronizeFile(candidateURL)
    }

    private static func removeGeneratedCandidate(_ candidateURL: URL, under directory: URL) throws {
        guard candidateURL.standardizedFileURL.deletingLastPathComponent() == directory.standardizedFileURL,
              candidateURL.lastPathComponent.hasPrefix("candidate-") else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        try validatePrivateDirectory(directory)
        let directoryFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(directoryFD) }
        let baseName = candidateURL.lastPathComponent
        for name in [baseName + "-wal", baseName + "-shm", baseName] {
            var metadata = stat()
            guard fstatat(directoryFD, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw StoreMigrationError.invalidMigrationEvidence
            }
            guard (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_nlink == 1,
                  metadata.st_uid == geteuid() else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            guard unlinkat(directoryFD, name, 0) == 0 else { throw StoreMigrationError.snapshotFailure }
        }
        guard fsync(directoryFD) == 0 else { throw StoreMigrationError.snapshotFailure }
    }

    private static func removeSnapshot(_ snapshotURL: URL, under directory: URL) throws {
        guard snapshotURL.standardizedFileURL.deletingLastPathComponent() == directory.standardizedFileURL,
              snapshotURL.lastPathComponent.hasPrefix("snapshot-") else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let directoryFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(directoryFD) }
        try validatePrivateDirectoryDescriptor(directoryFD)
        var metadata = stat()
        guard fstatat(directoryFD, snapshotURL.lastPathComponent, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid(),
              unlinkat(directoryFD, snapshotURL.lastPathComponent, 0) == 0,
              fsync(directoryFD) == 0 else {
            throw StoreMigrationError.snapshotFailure
        }
    }

    private static func fileExistsWithoutFollowing(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0
    }

    /// Promotes only the exact durable candidate whose source snapshot still matches the
    /// authoritative store. The source snapshot is retained for recovery and is never removed
    /// as part of promotion.
    static func promoteValidatedCandidate(
        _ candidateURL: URL,
        to storeURL: URL,
        snapshot: StoreMigrationSnapshot,
        sourceSchema: StoreSchema,
        destinationSchema: StoreSchema,
        installationID: InstallationID,
        sourceModel: NSManagedObjectModel,
        destinationModel: NSManagedObjectModel,
        migrationDirectoryURL: URL,
        authority: StoreMigrationAuthority,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> StoreMigrationPromotionResult {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: storeURL)
        guard candidateURL.standardizedFileURL.deletingLastPathComponent() == migrationDirectoryURL.standardizedFileURL,
              snapshot.fileURL.standardizedFileURL.deletingLastPathComponent().path == migrationDirectoryURL.standardizedFileURL.path,
              sourceSchema.id == destinationSchema.id,
              snapshot.sourceSchemaID == sourceSchema.id.rawValue,
              snapshot.sourceVersion == sourceSchema.version,
              snapshot.installationID == installationID.rawValue,
              destinationSchema.version > sourceSchema.version else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let coordinators = StoreMigrationCoordinatorRegistry.shared
        try coordinators.beginExclusiveMigration(for: storeURL)
        defer { coordinators.endExclusiveMigration(for: storeURL) }
        try validatePrivateDirectory(migrationDirectoryURL)
        try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: sourceModel)
        guard var attempt = try readAttempt(under: migrationDirectoryURL),
              attempt.attemptID == snapshot.attemptID,
              attempt.installationID == installationID.rawValue,
              attempt.schemaID == destinationSchema.id.rawValue,
              attempt.sourceVersion == sourceSchema.version,
              attempt.destinationVersion == destinationSchema.version,
              attempt.phase == .candidateValidated || attempt.phase == .promotionPending,
              attempt.snapshotName == snapshot.fileURL.lastPathComponent,
              attempt.snapshotDigest == snapshot.digest,
              attempt.candidateName == candidateURL.lastPathComponent,
              let candidateDigest = attempt.candidateDigest,
              let candidateIdentityDigest = attempt.candidateIdentityDigest,
              let candidateContentDigest = attempt.candidateContentDigest,
              try fileDigest(candidateURL) == candidateDigest else {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        let sourceIdentity = try privateStoreIdentity(at: storeURL, model: sourceModel)
        let snapshotIdentity = try privateStoreIdentity(at: snapshot.fileURL, model: sourceModel)
        guard sourceIdentity == snapshotIdentity else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let candidateMetadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: candidateURL,
            options: nil
        )
        guard modelMatchesStoreMetadata(destinationModel, metadata: candidateMetadata) else {
            throw StoreMigrationError.invalidSnapshot
        }
        let candidateIdentity = try privateStoreIdentity(at: candidateURL, model: destinationModel)
        let candidateLogicalDigest = try storeContentDigest(at: candidateURL, model: destinationModel)
        guard candidateIdentity.installationID == installationID.rawValue,
              candidateIdentity.schemaID == destinationSchema.id.rawValue,
              candidateIdentity.schemaVersion == destinationSchema.version,
              try identityDigest(candidateIdentity) == candidateIdentityDigest,
              candidateLogicalDigest == candidateContentDigest else {
            throw StoreMigrationError.invalidSnapshot
        }
        try verifySQLiteIntegrity(at: candidateURL)

        let sourceStoreDigest = try fileDigest(storeURL)
        let sourceLogicalDigest = try storeContentDigest(at: storeURL, model: sourceModel)
        let sourceIdentityDigest = try identityDigest(sourceIdentity)
        guard (attempt.sourceIdentityDigest == nil || attempt.sourceIdentityDigest == sourceIdentityDigest),
              let expectedSourceContentDigest = attempt.sourceContentDigest,
              sourceLogicalDigest == expectedSourceContentDigest else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        attempt.sourceStoreDigest = sourceStoreDigest
        attempt.sourceContentDigest = sourceLogicalDigest
        attempt.sourceIdentityDigest = sourceIdentityDigest
        attempt.candidateIdentityDigest = candidateIdentityDigest
        attempt.candidateContentDigest = candidateLogicalDigest
        attempt.lastVerifiedAuthoritativeDigest = sourceStoreDigest
        attempt.lastVerifiedAuthoritativeVersion = sourceSchema.version
        attempt.recoveryPhase = "source-verified"
        attempt.phase = .promotionPending
        try writeAttempt(attempt, under: migrationDirectoryURL)
        try faults.check(.beforePromotion)
        let destinationCoordinator = NSPersistentStoreCoordinator(managedObjectModel: destinationModel)
        do {
            try faults.check(.promotionCallFailure)
            try destinationCoordinator.replacePersistentStore(
                at: storeURL,
                destinationOptions: nil,
                withPersistentStoreFrom: candidateURL,
                sourceOptions: nil,
                ofType: NSSQLiteStoreType
            )
        } catch {
            if promotedCandidateMatches(
                storeURL,
                candidateURL: candidateURL,
                expected: candidateIdentity,
                candidateDigest: candidateDigest,
                candidateIdentityDigest: candidateIdentityDigest,
                candidateContentDigest: candidateLogicalDigest,
                model: destinationModel
            ) {
                return persistPromotionCompletion(
                    &attempt,
                    storeURL: storeURL,
                    authoritativeIdentity: candidateIdentity,
                    migrationDirectoryURL: migrationDirectoryURL,
                    faults: faults,
                    resultOnSuccess: .reconciled(attemptID: attempt.attemptID)
                )
            }
            if sourceStoreMatches(
                storeURL,
                expected: snapshotIdentity,
                expectedContentDigest: sourceLogicalDigest,
                model: sourceModel
            ) {
                attempt.phase = .promotionFailed
                attempt.recoveryPhase = "promotion-failed-source-intact"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                throw StoreMigrationError.snapshotFailure
            }
            attempt.phase = .promotionOutcomeUnknown
            attempt.recoveryPhase = "promotion-outcome-unknown"
            try? writeAttempt(attempt, under: migrationDirectoryURL)
            throw StoreMigrationError.recoveryRequired
        }

        // This hook models termination immediately after the replacement syscall. The
        // durable phase remains promotionPending, so startup recovery must inspect the store.
        try faults.afterReplacement?(storeURL)
        try faults.check(.afterPromotion)
        guard promotedCandidateMatches(
            storeURL,
            candidateURL: candidateURL,
            expected: candidateIdentity,
            candidateDigest: candidateDigest,
            candidateIdentityDigest: candidateIdentityDigest,
            candidateContentDigest: candidateLogicalDigest,
            model: destinationModel
        ) else {
            guard authoritativeStoreMatches(storeURL, expected: candidateIdentity, model: destinationModel) else {
                attempt.phase = .promotionOutcomeUnknown
                attempt.recoveryPhase = "authoritative-state-unrecognized"
                try? writeAttempt(attempt, under: migrationDirectoryURL)
                throw StoreMigrationError.recoveryRequired
            }
            // The candidate was promoted but failed integrity/digest validation. Rollback is
            // permitted only while the exact candidate identity remains authoritative and the
            // previously verified source snapshot remains intact.
            try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: sourceModel)
            attempt.phase = .rollbackStarted
            attempt.recoveryPhase = "rollback-authorized-invalid-candidate"
            try writeAttempt(attempt, under: migrationDirectoryURL)
            do {
                try faults.check(.duringRollback)
                let sourceCoordinator = NSPersistentStoreCoordinator(managedObjectModel: sourceModel)
                try sourceCoordinator.replacePersistentStore(
                    at: storeURL,
                    destinationOptions: nil,
                    withPersistentStoreFrom: snapshot.fileURL,
                    sourceOptions: nil,
                    ofType: NSSQLiteStoreType
                )
                guard sourceStoreMatches(
                    storeURL,
                    expected: snapshotIdentity,
                    expectedContentDigest: expectedSourceContentDigest,
                    model: sourceModel
                ) else {
                    attempt.phase = .rollbackOutcomeUnknown
                    attempt.recoveryPhase = "rollback-authority-unverified"
                    try? writeAttempt(attempt, under: migrationDirectoryURL)
                    throw StoreMigrationError.recoveryRequired
                }
                attempt.phase = .rollbackCompleted
                attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
                attempt.lastVerifiedAuthoritativeVersion = sourceSchema.version
                attempt.recoveryPhase = "rollback-source-verified"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                try faults.check(.afterRollbackCompletion)
                attempt.phase = .recoveryCompleted
                try writeAttempt(attempt, under: migrationDirectoryURL)
            } catch {
                if attempt.phase != .rollbackOutcomeUnknown && attempt.phase != .rollbackCompleted {
                    attempt.phase = .rollbackOutcomeUnknown
                    attempt.recoveryPhase = "rollback-outcome-unknown"
                    try? writeAttempt(attempt, under: migrationDirectoryURL)
                }
                throw StoreMigrationError.recoveryRequired
            }
            throw StoreMigrationError.invalidSnapshot
        }

        return persistPromotionCompletion(
            &attempt,
            storeURL: storeURL,
            authoritativeIdentity: candidateIdentity,
            migrationDirectoryURL: migrationDirectoryURL,
            faults: faults,
            resultOnSuccess: .promoted(attemptID: attempt.attemptID)
        )
    }

    private static func persistPromotionCompletion(
        _ attempt: inout StoreMigrationAttempt,
        storeURL: URL,
        authoritativeIdentity: PrivateStoreIdentity,
        migrationDirectoryURL: URL,
        faults: StoreMigrationFaultPlan,
        resultOnSuccess: StoreMigrationPromotionResult
    ) -> StoreMigrationPromotionResult {
        do {
            try faults.check(.beforeCompletionEvidence)
            attempt.phase = .promotionCompleted
            attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
            attempt.lastVerifiedAuthoritativeVersion = authoritativeIdentity.schemaVersion
            attempt.recoveryPhase = "destination-candidate-verified"
            try writeAttempt(attempt, under: migrationDirectoryURL)
            try faults.check(.duringCompletionEvidence)
            attempt.phase = .completed
            attempt.recoveryPhase = "completion-evidence-verified"
            try writeAttempt(attempt, under: migrationDirectoryURL)
            return resultOnSuccess
        } catch {
            // The destination is already authoritative. Preserve the last-good snapshot and
            // report pending evidence; recovery will reconcile this exact attempt on restart.
            return .promotedAwaitingEvidence(attemptID: attempt.attemptID)
        }
    }

    private static func promotedCandidateMatches(
        _ storeURL: URL,
        candidateURL: URL,
        expected: PrivateStoreIdentity,
        candidateDigest: String,
        candidateIdentityDigest: String,
        candidateContentDigest: String,
        model: NSManagedObjectModel
    ) -> Bool {
        guard (try? fileDigest(candidateURL)) == candidateDigest,
              let candidate = try? privateStoreIdentity(at: candidateURL, model: model),
              candidate == expected,
              (try? identityDigest(candidate)) == candidateIdentityDigest,
              (try? storeContentDigest(at: candidateURL, model: model)) == candidateContentDigest,
              authoritativeStoreMatches(storeURL, expected: expected, model: model),
              let actual = try? privateStoreIdentity(at: storeURL, model: model),
              (try? identityDigest(actual)) == candidateIdentityDigest,
              (try? storeContentDigest(at: storeURL, model: model)) == candidateContentDigest,
              (try? verifySQLiteIntegrity(at: storeURL)) != nil else {
            return false
        }
        return true
    }

    private static func sourceStoreMatches(
        _ storeURL: URL,
        expected: PrivateStoreIdentity,
        expectedContentDigest: String,
        model: NSManagedObjectModel
    ) -> Bool {
        authoritativeStoreMatches(storeURL, expected: expected, model: model)
            && (try? storeContentDigest(at: storeURL, model: model)) == expectedContentDigest
            && (try? verifySQLiteIntegrity(at: storeURL)) != nil
    }

    static func readAttempt(under migrationDirectoryURL: URL) throws -> StoreMigrationAttempt? {
        let directoryFD = Darwin.open(
            migrationDirectoryURL.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directoryFD >= 0 else {
            if errno == ENOENT { return nil }
            throw StoreMigrationError.invalidMigrationEvidence
        }
        defer { _ = Darwin.close(directoryFD) }
        try validatePrivateDirectoryDescriptor(directoryFD)
        let descriptor = openat(directoryFD, stateFileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw StoreMigrationError.invalidMigrationEvidence
        }
        defer { _ = Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o077) == 0,
              metadata.st_size >= 0,
              metadata.st_size <= 32_768 else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        var bytes = [UInt8](repeating: 0, count: Int(metadata.st_size))
        var count = 0
        while count < bytes.count {
            let remaining = bytes.count - count
            let result = bytes.withUnsafeMutableBytes { buffer -> Int in
                guard let baseAddress = buffer.baseAddress else { return -1 }
                return Darwin.read(descriptor, baseAddress.advanced(by: count), remaining)
            }
            guard result > 0 else { throw StoreMigrationError.invalidMigrationEvidence }
            count += result
        }
        let attempt = try JSONDecoder().decode(StoreMigrationAttempt.self, from: Data(bytes))
        let snapshotMetadataIsValid: Bool
        if let snapshotName = attempt.snapshotName, let snapshotDigest = attempt.snapshotDigest {
            snapshotMetadataIsValid = snapshotName == "snapshot-\(attempt.attemptID.uuidString.lowercased()).sqlite"
                && isSHA256Digest(snapshotDigest)
                && snapshotDigest == attempt.sourceFamilyDigest
        } else {
            snapshotMetadataIsValid = attempt.snapshotName == nil && attempt.snapshotDigest == nil
        }
        let candidateMetadataIsValid: Bool
        if let candidateName = attempt.candidateName, let candidateDigest = attempt.candidateDigest {
            candidateMetadataIsValid = candidateName.hasPrefix("candidate-\(attempt.attemptID.uuidString.lowercased())-")
                && URL(fileURLWithPath: candidateName).lastPathComponent == candidateName
                && isSHA256Digest(candidateDigest)
                && attempt.candidateIdentityDigest.map(isSHA256Digest) == true
                && attempt.candidateContentDigest.map(isSHA256Digest) == true
        } else {
            candidateMetadataIsValid = attempt.candidateName == nil
                && attempt.candidateDigest == nil
                && attempt.candidateIdentityDigest == nil
                && attempt.candidateContentDigest == nil
        }
        guard attempt.formatVersion == StoreMigrationAttempt.formatVersion,
              attempt.sourceVersion > 0,
              attempt.destinationVersion >= attempt.sourceVersion,
              isSHA256Digest(attempt.sourceFamilyDigest),
              attempt.sourceStoreDigest.map(isSHA256Digest) ?? true,
              attempt.sourceContentDigest.map(isSHA256Digest) ?? true,
              attempt.sourceIdentityDigest.map(isSHA256Digest) ?? true,
              attempt.candidateIdentityDigest.map(isSHA256Digest) ?? true,
              attempt.candidateContentDigest.map(isSHA256Digest) ?? true,
              attempt.lastVerifiedAuthoritativeDigest.map(isSHA256Digest) ?? true,
              snapshotMetadataIsValid,
              candidateMetadataIsValid else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        return attempt
    }

    static func record(
        _ attempt: StoreMigrationAttempt,
        phase: StoreMigrationPhase,
        under directory: URL,
        authority: StoreMigrationAuthority
    ) throws -> StoreMigrationAttempt {
        try validateAuthority(authority, migrationDirectory: directory)
        try validatePrivateDirectory(directory)
        var updated = attempt
        updated.phase = phase
        try writeAttempt(updated, under: directory)
        return updated
    }

    /// Removes the previous-schema snapshot only after a durable completed outcome and after
    /// confirming that no coordinator in this process is attached to the authoritative store.
    /// The cleanup phase makes a crash after unlink safe to retry.
    static func cleanupCompletedSnapshot(
        attemptID: UUID,
        storeURL: URL,
        sourceSchema: StoreSchema,
        destinationSchema: StoreSchema,
        installationID: InstallationID,
        sourceModel: NSManagedObjectModel,
        destinationModel: NSManagedObjectModel,
        migrationDirectoryURL: URL,
        authority: StoreMigrationAuthority,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> StoreMigrationCleanupResult {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: storeURL)
        guard sourceSchema.id == destinationSchema.id else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let coordinators = StoreMigrationCoordinatorRegistry.shared
        try coordinators.beginExclusiveMigration(for: storeURL)
        defer { coordinators.endExclusiveMigration(for: storeURL) }
        try validatePrivateDirectory(migrationDirectoryURL)
        guard var attempt = try readAttempt(under: migrationDirectoryURL),
              attempt.attemptID == attemptID,
              attempt.installationID == installationID.rawValue,
              attempt.schemaID == destinationSchema.id.rawValue,
              attempt.sourceVersion == sourceSchema.version,
              attempt.destinationVersion == destinationSchema.version,
              attempt.phase == .completed || attempt.phase == .cleanupPending else {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        let authoritativeIdentity = try privateStoreIdentity(at: storeURL, model: destinationModel)
        guard authoritativeIdentity.installationID == installationID.rawValue,
              authoritativeIdentity.schemaID == destinationSchema.id.rawValue,
              authoritativeIdentity.schemaVersion == destinationSchema.version else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        guard let snapshotName = attempt.snapshotName,
              let snapshotDigest = attempt.snapshotDigest,
              snapshotName == "snapshot-\(attempt.attemptID.uuidString.lowercased()).sqlite",
              snapshotDigest == attempt.sourceFamilyDigest,
              isSHA256Digest(snapshotDigest) else {
            if attempt.phase == .cleanupPending,
               attempt.snapshotName == nil,
               attempt.snapshotDigest == nil {
                return .alreadyCleaned(attemptID: attemptID)
            }
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let snapshotURL = migrationDirectoryURL.appendingPathComponent(snapshotName, isDirectory: false)
        if fileExistsWithoutFollowing(snapshotURL) {
            let snapshot = StoreMigrationSnapshot(
                attemptID: attempt.attemptID,
                fileURL: snapshotURL,
                digest: snapshotDigest,
                sourceSchemaID: sourceSchema.id.rawValue,
                sourceVersion: sourceSchema.version,
                installationID: installationID.rawValue
            )
            try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: sourceModel)
            guard let sourceContentDigest = attempt.sourceContentDigest,
                  try storeContentDigest(at: snapshot.fileURL, model: sourceModel) == sourceContentDigest else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            if sourceSchema.version == destinationSchema.version {
                guard try privateStoreIdentity(at: snapshotURL, model: sourceModel) == authoritativeIdentity else {
                    throw StoreMigrationError.invalidMigrationEvidence
                }
            }
        } else if attempt.phase == .completed {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        if sourceSchema.version < destinationSchema.version {
            guard let candidateName = attempt.candidateName,
                  let candidateDigest = attempt.candidateDigest,
                  candidateName.hasPrefix("candidate-\(attempt.attemptID.uuidString.lowercased())-"),
                  URL(fileURLWithPath: candidateName).lastPathComponent == candidateName,
                  isSHA256Digest(candidateDigest) else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            let candidateURL = migrationDirectoryURL.appendingPathComponent(candidateName, isDirectory: false)
            try validatePrivateRegularFile(candidateURL)
            guard try fileDigest(candidateURL) == candidateDigest else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            let candidateMetadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType,
                at: candidateURL,
                options: nil
            )
            guard modelMatchesStoreMetadata(destinationModel, metadata: candidateMetadata),
                  try privateStoreIdentity(at: candidateURL, model: destinationModel) == authoritativeIdentity else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
            try verifySQLiteIntegrity(at: candidateURL)
        } else {
            guard attempt.candidateName == nil, attempt.candidateDigest == nil else {
                throw StoreMigrationError.invalidMigrationEvidence
            }
        }

        if attempt.phase == .completed {
            attempt.phase = .cleanupPending
            try writeAttempt(attempt, under: migrationDirectoryURL)
        }
        if fileExistsWithoutFollowing(snapshotURL) {
            try removeSnapshot(snapshotURL, under: migrationDirectoryURL)
        }
        // The durable cleanupPending phase makes interruption after unlink idempotent.
        try faults.check(.recoveryCleanup)
        attempt.snapshotName = nil
        attempt.snapshotDigest = nil
        attempt.phase = .completed
        try writeAttempt(attempt, under: migrationDirectoryURL)
        return .removedSnapshot(attemptID: attemptID)
    }

    /// Resolves durable startup evidence before PrivateStore exposes a writable context.
    /// With only V1 in the repository, it can safely finalize a snapshot-only V1 no-op and
    /// reconcile an already-promoted supported version. Other phases remain explicitly pending.
    static func recoverInterruptedAttempt(
        storeURL: URL,
        migrationDirectoryURL: URL,
        schema: StoreSchema,
        installationID: InstallationID,
        model: NSManagedObjectModel,
        authority: StoreMigrationAuthority,
        registry: StoreMigrationRouteRegistry? = nil,
        faults: StoreMigrationFaultPlan = .none
    ) throws -> StoreMigrationStartupRecovery {
        try validateAuthority(authority, migrationDirectory: migrationDirectoryURL, store: storeURL)
        guard var attempt = try readAttempt(under: migrationDirectoryURL) else { return .noAttempt }
        guard attempt.installationID == installationID.rawValue,
              attempt.schemaID == schema.id.rawValue else {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        if attempt.phase == .completed {
            // Completed attempts are historical evidence. They must not prevent a later
            // explicit route from the currently stored schema to a newer requested schema.
            return .alreadyCompleted(attemptID: attempt.attemptID)
        }
        if attempt.recoveryPhase?.hasPrefix("writer-protocol-") == true {
            // Only writer-protocol startup can resume this intent. The migration-only
            // engine must not translate it into a V1 rollback or admit a V1 writer.
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }

        let coordinators = StoreMigrationCoordinatorRegistry.shared
        try coordinators.beginExclusiveMigration(for: storeURL)
        defer { coordinators.endExclusiveMigration(for: storeURL) }
        guard try readAttempt(under: migrationDirectoryURL) == attempt else {
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }

        let route = registry?.route(from: attempt.sourceVersion, to: attempt.destinationVersion)
        let sourceModel = route?.first?.sourceModel
            ?? (attempt.sourceVersion == schema.version ? model : nil)
        let destinationModel = route?.last?.destinationModel
            ?? (attempt.destinationVersion == schema.version ? model : nil)
        guard let sourceModel else {
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }
        let sourceSchema = try StoreSchema(
            id: schema.id,
            version: attempt.sourceVersion,
            minimumReadableVersion: attempt.sourceVersion
        )
        let snapshotOnlyNoOp = attempt.phase == .snapshotPrepared
            && attempt.destinationVersion == attempt.sourceVersion
        if !snapshotOnlyNoOp
            && (attempt.phase == .snapshotPrepared
                || attempt.phase == .migrationInProgress
                || attempt.phase == .candidateValidated) {
            guard schema.version == attempt.sourceVersion,
                  let sourceContentDigest = attempt.sourceContentDigest,
                  let sourceDigest = attempt.sourceIdentityDigest,
                  let snapshotName = attempt.snapshotName,
                  let snapshotDigest = attempt.snapshotDigest,
                  snapshotName == "snapshot-\(attempt.attemptID.uuidString.lowercased()).sqlite",
                  snapshotDigest == attempt.sourceFamilyDigest,
                  let sourceIdentity = try? privateStoreIdentity(at: storeURL, model: sourceModel),
                  sourceIdentity.schemaID == schema.id.rawValue,
                  sourceIdentity.schemaVersion == attempt.sourceVersion,
                  sourceIdentity.installationID == installationID.rawValue,
                  (try? identityDigest(sourceIdentity)) == sourceDigest,
                  (try? storeContentDigest(at: storeURL, model: sourceModel)) == sourceContentDigest else {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            let snapshot = StoreMigrationSnapshot(
                attemptID: attempt.attemptID,
                fileURL: migrationDirectoryURL.appendingPathComponent(snapshotName, isDirectory: false),
                digest: snapshotDigest,
                sourceSchemaID: attempt.schemaID,
                sourceVersion: attempt.sourceVersion,
                installationID: attempt.installationID
            )
            do {
                try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: sourceModel)
                guard try storeContentDigest(at: snapshot.fileURL, model: sourceModel) == sourceContentDigest else {
                    return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                }
            } catch {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
            attempt.lastVerifiedAuthoritativeVersion = attempt.sourceVersion
            attempt.recoveryPhase = "source-verified-before-promotion"
            attempt.phase = .recoveryCompleted
            try writeAttempt(attempt, under: migrationDirectoryURL)
            return .recoveredNoOp(attemptID: attempt.attemptID)
        }
        guard let destinationModel else {
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }
        guard let currentMetadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: nil
        ) else {
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }
        let currentIdentity: PrivateStoreIdentity
        if modelMatchesStoreMetadata(destinationModel, metadata: currentMetadata),
           let destination = try? privateStoreIdentity(at: storeURL, model: destinationModel),
           destination.schemaVersion == attempt.destinationVersion {
            currentIdentity = destination
        } else if modelMatchesStoreMetadata(sourceModel, metadata: currentMetadata),
                  let source = try? privateStoreIdentity(at: storeURL, model: sourceModel),
                  source.schemaVersion == attempt.sourceVersion {
            currentIdentity = source
        } else {
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }
        guard currentIdentity.installationID == installationID.rawValue,
              currentIdentity.schemaID == schema.id.rawValue else {
            throw StoreMigrationError.invalidMigrationEvidence
        }

        if attempt.phase == .cleanupPending {
            guard currentIdentity.schemaVersion == attempt.destinationVersion,
                  schema.version == attempt.destinationVersion else {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            return .alreadyCompleted(attemptID: attempt.attemptID)
        }

        if attempt.phase == .promotionPending
            || attempt.phase == .promotionOutcomeUnknown
            || attempt.phase == .promotionCompleted
            || attempt.phase == .promotionFailed
            || attempt.phase == .rollbackStarted
            || attempt.phase == .rollbackOutcomeUnknown
            || attempt.phase == .rollbackCompleted
            || attempt.phase == .recoveryCompleted {
            guard let snapshotName = attempt.snapshotName,
                  let snapshotDigest = attempt.snapshotDigest,
                  snapshotName == "snapshot-\(attempt.attemptID.uuidString.lowercased()).sqlite",
                  snapshotDigest == attempt.sourceFamilyDigest else {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            let snapshot = StoreMigrationSnapshot(
                attemptID: attempt.attemptID,
                fileURL: migrationDirectoryURL.appendingPathComponent(snapshotName, isDirectory: false),
                digest: snapshotDigest,
                sourceSchemaID: attempt.schemaID,
                sourceVersion: attempt.sourceVersion,
                installationID: attempt.installationID
            )
            try verifySnapshot(snapshot, schema: sourceSchema, installationID: installationID, model: sourceModel)
            guard let sourceContentDigest = attempt.sourceContentDigest,
                  try storeContentDigest(at: snapshot.fileURL, model: sourceModel) == sourceContentDigest else {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            let candidateURL: URL? = attempt.candidateName.flatMap { name in
                guard name == "candidate-\(attempt.attemptID.uuidString.lowercased())-1.sqlite"
                        || (name.hasPrefix("candidate-\(attempt.attemptID.uuidString.lowercased())-")
                            && !name.contains("/")) else {
                    return nil
                }
                return migrationDirectoryURL.appendingPathComponent(name, isDirectory: false)
            }
            let promoted: Bool
            if let candidateURL,
               let candidateDigest = attempt.candidateDigest,
               let candidateIdentityDigest = attempt.candidateIdentityDigest,
               let candidateContentDigest = attempt.candidateContentDigest,
               let candidateIdentity = try? privateStoreIdentity(at: candidateURL, model: destinationModel) {
                promoted = promotedCandidateMatches(
                    storeURL,
                    candidateURL: candidateURL,
                    expected: candidateIdentity,
                    candidateDigest: candidateDigest,
                    candidateIdentityDigest: candidateIdentityDigest,
                    candidateContentDigest: candidateContentDigest,
                    model: destinationModel
                )
            } else {
                promoted = false
            }
            if promoted {
                guard currentIdentity.schemaVersion == attempt.destinationVersion else {
                    return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                }
                attempt.phase = .promotionCompleted
                attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
                attempt.lastVerifiedAuthoritativeVersion = attempt.destinationVersion
                attempt.recoveryPhase = "restart-verified-promoted-candidate"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                attempt.phase = .completed
                attempt.recoveryPhase = "restart-completion-evidence-verified"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                return .alreadyCompleted(attemptID: attempt.attemptID)
            }

            let sourceIdentity = try privateStoreIdentity(at: snapshot.fileURL, model: sourceModel)
            let sourceStillAuthoritative = currentIdentity == sourceIdentity
                && (try? storeContentDigest(at: storeURL, model: sourceModel)) == sourceContentDigest

            if attempt.phase == .recoveryCompleted && sourceStillAuthoritative {
                return .recoveredNoOp(attemptID: attempt.attemptID)
            }
            if attempt.phase == .rollbackCompleted {
                guard sourceStillAuthoritative else {
                    return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                }
                attempt.phase = .recoveryCompleted
                attempt.recoveryPhase = "restart-completed-verified-rollback"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                return .recoveredNoOp(attemptID: attempt.attemptID)
            }
            if sourceStillAuthoritative,
               attempt.phase == .promotionPending
                    || attempt.phase == .promotionOutcomeUnknown
                    || attempt.phase == .promotionFailed {
                attempt.phase = .promotionFailed
                attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
                attempt.lastVerifiedAuthoritativeVersion = attempt.sourceVersion
                attempt.recoveryPhase = "restart-verified-source-remains-authoritative"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                attempt.phase = .recoveryCompleted
                try writeAttempt(attempt, under: migrationDirectoryURL)
                return .recoveredNoOp(attemptID: attempt.attemptID)
            }

            if attempt.phase == .rollbackStarted || attempt.phase == .rollbackOutcomeUnknown {
                if sourceStillAuthoritative {
                    attempt.phase = .rollbackCompleted
                    attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
                    attempt.lastVerifiedAuthoritativeVersion = attempt.sourceVersion
                    attempt.recoveryPhase = "restart-verified-rollback"
                    try writeAttempt(attempt, under: migrationDirectoryURL)
                    attempt.phase = .recoveryCompleted
                    try writeAttempt(attempt, under: migrationDirectoryURL)
                    return .recoveredNoOp(attemptID: attempt.attemptID)
                }
                // A durable rollback phase is itself the owner-approved recovery decision.
                // The source snapshot was verified above. Resume only while the authoritative
                // store still has the exact candidate identity/revision recorded before the
                // failed validation; a newer committed revision is never overwritten.
                let currentIdentityDigest = try identityDigest(currentIdentity)
                let rollbackWasAuthorized = [
                    "rollback-authorized-invalid-candidate",
                    "rollback-outcome-unknown",
                    "restart-resuming-authorized-rollback",
                    "restart-rollback-outcome-unknown"
                ].contains(attempt.recoveryPhase ?? "")
                guard rollbackWasAuthorized,
                      currentIdentity.schemaVersion == attempt.destinationVersion,
                      currentIdentityDigest == attempt.candidateIdentityDigest else {
                    return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                }
                try faults.check(.duringRollback)
                attempt.phase = .rollbackStarted
                attempt.recoveryPhase = "restart-resuming-authorized-rollback"
                try writeAttempt(attempt, under: migrationDirectoryURL)
                let sourceCoordinator = NSPersistentStoreCoordinator(managedObjectModel: sourceModel)
                do {
                    try sourceCoordinator.replacePersistentStore(
                        at: storeURL,
                        destinationOptions: nil,
                        withPersistentStoreFrom: snapshot.fileURL,
                        sourceOptions: nil,
                        ofType: NSSQLiteStoreType
                    )
                    guard sourceStoreMatches(
                        storeURL,
                        expected: sourceIdentity,
                        expectedContentDigest: sourceContentDigest,
                        model: sourceModel
                    ) else {
                        attempt.phase = .rollbackOutcomeUnknown
                        attempt.recoveryPhase = "restart-rollback-outcome-unknown"
                        try? writeAttempt(attempt, under: migrationDirectoryURL)
                        return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                    }
                    attempt.phase = .rollbackCompleted
                    attempt.lastVerifiedAuthoritativeDigest = try fileDigest(storeURL)
                    attempt.lastVerifiedAuthoritativeVersion = attempt.sourceVersion
                    attempt.recoveryPhase = "restart-rollback-source-verified"
                    try writeAttempt(attempt, under: migrationDirectoryURL)
                    attempt.phase = .recoveryCompleted
                    try writeAttempt(attempt, under: migrationDirectoryURL)
                    return .recoveredNoOp(attemptID: attempt.attemptID)
                } catch {
                    attempt.phase = .rollbackOutcomeUnknown
                    attempt.recoveryPhase = "restart-rollback-outcome-unknown"
                    try? writeAttempt(attempt, under: migrationDirectoryURL)
                    return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
                }
            }
            return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
        }

        if attempt.phase == .snapshotPrepared,
           attempt.sourceVersion == attempt.destinationVersion,
           attempt.sourceVersion == schema.version,
           let name = attempt.snapshotName,
           name == "snapshot-\(attempt.attemptID.uuidString.lowercased()).sqlite",
           let digest = attempt.snapshotDigest, digest == attempt.sourceFamilyDigest {
            let snapshotURL = migrationDirectoryURL.appendingPathComponent(name, isDirectory: false)
            let snapshot = StoreMigrationSnapshot(
                attemptID: attempt.attemptID,
                fileURL: snapshotURL,
                digest: digest,
                sourceSchemaID: attempt.schemaID,
                sourceVersion: attempt.sourceVersion,
                installationID: attempt.installationID
            )
            try verifySnapshot(snapshot, schema: schema, installationID: installationID, model: model)
            let snapshotIdentity = try privateStoreIdentity(at: snapshotURL, model: model)
            let snapshotContent = try storeContentDigest(at: snapshotURL, model: model)
            guard attempt.sourceContentDigest.map({ $0 == snapshotContent }) ?? true,
                  snapshotIdentity == currentIdentity,
                  sourceStoreMatches(
                    storeURL, expected: snapshotIdentity, expectedContentDigest: snapshotContent, model: model
                  ) else {
                return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
            }
            _ = try record(attempt, phase: .completed, under: migrationDirectoryURL, authority: authority)
            return .recoveredNoOp(attemptID: attempt.attemptID)
        }

        return .recoveryRequired(attemptID: attempt.attemptID, sourceVersion: attempt.sourceVersion)
    }

    private static func writeAttempt(
        _ attempt: StoreMigrationAttempt, under directory: URL, name: String = stateFileName
    ) throws {
        try validatePrivateDirectory(directory)
        let data = try JSONEncoder.sorted.encode(attempt)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url, options: .atomic)
        try setProtection(at: url, directory: false)
        try synchronizeFile(url)
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw StoreMigrationError.invalidMigrationEvidence }
    }

    private static func privateStoreIdentity(at url: URL, model: NSManagedObjectModel) throws -> PrivateStoreIdentity {
        try validatePrivateRegularFile(url)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let options: [AnyHashable: Any] = [
            NSReadOnlyPersistentStoreOption: true,
            NSMigratePersistentStoresAutomaticallyOption: false,
            NSInferMappingModelAutomaticallyOption: false
        ]
        let persistentStore = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: options
        )
        defer { try? coordinator.remove(persistentStore) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            request.fetchLimit = 2
            let rows = try context.fetch(request)
            guard rows.count == 1,
                  rows[0].value(forKey: "key") as? String == "schema",
                  let schemaRaw = rows[0].value(forKey: "schemaID") as? String,
                  let schemaID = UUID(uuidString: schemaRaw),
                  let version = rows[0].value(forKey: "schemaVersion") as? Int64,
                  version > 0, version <= Int64(UInt32.max),
                  let installationRaw = rows[0].value(forKey: "installationID") as? String,
                  let installationID = UUID(uuidString: installationRaw),
                  let revision = rows[0].value(forKey: "revisionValue") as? String,
                  UInt64(revision) != nil else {
                throw StoreMigrationError.invalidSnapshot
            }
            return PrivateStoreIdentity(
                schemaID: schemaID,
                schemaVersion: UInt32(version),
                installationID: installationID,
                revisionValue: revision
            )
        }
    }

    private static func modelMatchesStoreMetadata(
        _ model: NSManagedObjectModel,
        metadata: [String: Any]
    ) -> Bool {
        guard let storedHashes = metadata[NSStoreModelVersionHashesKey] as? [String: Data] else { return false }
        let rawIdentifiers = metadata[NSStoreModelVersionIdentifiersKey]
        let storedIdentifiers: Set<String>
        if let identifiers = rawIdentifiers as? Set<String> {
            storedIdentifiers = identifiers
        } else if let identifiers = rawIdentifiers as? [String] {
            storedIdentifiers = Set(identifiers)
        } else if let identifiers = rawIdentifiers as? NSSet {
            storedIdentifiers = Set(identifiers.compactMap { $0 as? String })
        } else {
            storedIdentifiers = []
        }
        return storedHashes == model.entityVersionHashesByName
            && Set(storedIdentifiers) == model.versionIdentifiers
    }

    private static func authoritativeStoreMatches(
        _ storeURL: URL,
        expected: PrivateStoreIdentity,
        model: NSManagedObjectModel
    ) -> Bool {
        guard let metadata = try? NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType,
            at: storeURL,
            options: nil
        ), modelMatchesStoreMetadata(model, metadata: metadata) else { return false }
        guard let actual = try? privateStoreIdentity(at: storeURL, model: model) else { return false }
        return actual == expected
    }

    private static func identityDigest(_ identity: PrivateStoreIdentity) throws -> String {
        let canonical = [
            identity.schemaID.uuidString.lowercased(),
            String(identity.schemaVersion),
            identity.installationID.uuidString.lowercased(),
            identity.revisionValue
        ].joined(separator: "|")
        return Self.digest(Data(canonical.utf8))
    }

    /// Hashes the managed store contents in a deterministic logical form. Core Data may rewrite
    /// SQLite pages while replacing a store, so the candidate artifact checksum is retained as
    /// provenance while this digest proves that the promoted database has the same rows/values.
    /// Relationships and transformable values are rejected until a route supplies a canonical
    /// representation for them; silently omitting such data would make promotion unverifiable.
    private static func storeContentDigest(
        at url: URL,
        model: NSManagedObjectModel,
        normalizeWriterMetadata: Bool = false,
        includeProviderRegistryRows: Bool = false
    ) throws -> String {
        try validatePrivateRegularFile(url)
        try verifySQLiteIntegrity(at: url)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: [
                NSReadOnlyPersistentStoreOption: true,
                NSMigratePersistentStoresAutomaticallyOption: false,
                NSInferMappingModelAutomaticallyOption: false
            ]
        )
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let entities = model.entities
            .filter { !$0.isAbstract }
            .sorted { ($0.name ?? "") < ($1.name ?? "") }
        return try context.performAndWait {
            var canonical = Data()
            for entity in entities {
                guard let entityName = entity.name,
                      entity.relationshipsByName.isEmpty else {
                    throw StoreMigrationError.invalidMigrationEvidence
                }
                appendString(entityName, to: &canonical)
                appendFrame(entity.versionHash, to: &canonical)
                let request = NSFetchRequest<NSManagedObject>(entityName: entityName)
                request.includesSubentities = false
                if normalizeWriterMetadata, entityName == "OwnerRecord" {
                    // V3 admission state is validated separately. Type 20 is additive on V3→V4,
                    // so it is excluded there and checked as exact preserved content on V4→V5.
                    request.predicate = includeProviderRegistryRows
                        ? NSPredicate(format: "keyFingerprint != %@", ConfigurationGenerationAdmissionStorage.stateKey)
                        : NSPredicate(format: "keyFingerprint != %@ AND recordTypeCode != %d",
                                      ConfigurationGenerationAdmissionStorage.stateKey, 20)
                }
                let attributes = entity.attributesByName.values
                    .filter({ !$0.isTransient })
                    .sorted(by: { $0.name < $1.name })
                let rows = try context.fetch(request).map { object in
                    var row = Data()
                    for attribute in attributes {
                        appendString(attribute.name, to: &row)
                        appendString(String(attribute.attributeType.rawValue), to: &row)
                        let isWriterMetadata = normalizeWriterMetadata && (
                            (entityName == "StoreMetadata" && ["schemaVersion", "revisionValue"].contains(attribute.name))
                                || (entityName == "ScopeRevision" && attribute.name == "schemaVersion")
                        )
                        let value = isWriterMetadata
                            ? Data("writer-protocol-transition".utf8)
                            : try canonicalAttributeValue(object.value(forKey: attribute.name), type: attribute.attributeType)
                        appendFrame(value, to: &row)
                    }
                    return row
                }.sorted { $0.lexicographicallyPrecedes($1) }
                appendUInt64(UInt64(rows.count), to: &canonical)
                for row in rows {
                    appendFrame(row, to: &canonical)
                }
            }
            return digest(canonical)
        }
    }

    private static func writerTransitionContentDigest(
        at url: URL,
        model: NSManagedObjectModel,
        sourceVersion: UInt32
    ) throws -> String {
        try storeContentDigest(
            at: url,
            model: model,
            normalizeWriterMetadata: true,
            includeProviderRegistryRows: sourceVersion >= PrivateStore.configurationRegistryWriterSchemaVersion
        )
    }

    /// The V3->V4 marker step must not rewrite or reset V3 owner-generation state. Compare every
    /// persisted admission-state/receipt attribute byte-for-byte across the migration; receipts
    /// are already part of the general transition digest, this explicit digest covers the state
    /// row that is excluded to permit the V2->V3 genesis insertion.
    private static func configurationGenerationAdmissionDigest(at url: URL, model: NSManagedObjectModel) throws -> String {
        try validatePrivateRegularFile(url)
        try verifySQLiteIntegrity(at: url)
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: [NSReadOnlyPersistentStoreOption: true,
                      NSMigratePersistentStoresAutomaticallyOption: false,
                      NSInferMappingModelAutomaticallyOption: false]
        )
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 100_001
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            request.predicate = NSPredicate(
                format: "recordTypeCode == %d OR recordTypeCode == %d OR keyFingerprint == %@ OR keyFingerprint BEGINSWITH %@",
                ConfigurationGenerationAdmissionStorage.stateCode,
                ConfigurationGenerationAdmissionStorage.receiptCode,
                ConfigurationGenerationAdmissionStorage.stateKey,
                ConfigurationGenerationAdmissionStorage.receiptKeyPrefix
            )
            let rows = try context.fetch(request)
            guard rows.count <= 100_000 else { throw StoreMigrationError.invalidMigrationEvidence }
            var keys = Set<String>()
            var canonical = Data()
            for row in rows {
                guard let key = row.value(forKey: "keyFingerprint") as? String,
                      keys.insert(key).inserted,
                      row.value(forKey: "ownerCode") as? Int16 == Int16.min,
                      let code = row.value(forKey: "recordTypeCode") as? Int16,
                      ((key == ConfigurationGenerationAdmissionStorage.stateKey
                        && code == ConfigurationGenerationAdmissionStorage.stateCode)
                        || (key.hasPrefix(ConfigurationGenerationAdmissionStorage.receiptKeyPrefix)
                            && code == ConfigurationGenerationAdmissionStorage.receiptCode)) else {
                    throw StoreMigrationError.invalidMigrationEvidence
                }
                var encoded = Data()
                for attribute in model.entitiesByName["OwnerRecord"]!.attributesByName.values
                    .filter({ !$0.isTransient }).sorted(by: { $0.name < $1.name }) {
                    appendString(attribute.name, to: &encoded)
                    appendString(String(attribute.attributeType.rawValue), to: &encoded)
                    appendFrame(try canonicalAttributeValue(row.value(forKey: attribute.name), type: attribute.attributeType),
                               to: &encoded)
                }
                appendFrame(encoded, to: &canonical)
            }
            return digest(canonical)
        }
    }

    private static func canonicalAttributeValue(_ value: Any?, type: NSAttributeType) throws -> Data {
        guard let value else { return Data([0]) }
        var encoded = Data([1])
        switch type {
        case .stringAttributeType:
            guard let value = value as? String else { throw StoreMigrationError.invalidMigrationEvidence }
            appendString(value, to: &encoded)
        case .binaryDataAttributeType:
            guard let value = value as? Data else { throw StoreMigrationError.invalidMigrationEvidence }
            appendFrame(value, to: &encoded)
        case .integer16AttributeType, .integer32AttributeType, .integer64AttributeType:
            guard let value = value as? NSNumber else { throw StoreMigrationError.invalidMigrationEvidence }
            appendUInt64(UInt64(bitPattern: value.int64Value), to: &encoded)
        case .booleanAttributeType:
            guard let value = value as? NSNumber else { throw StoreMigrationError.invalidMigrationEvidence }
            encoded.append(value.boolValue ? 1 : 0)
        case .floatAttributeType:
            guard let value = value as? NSNumber else { throw StoreMigrationError.invalidMigrationEvidence }
            appendUInt64(UInt64(value.floatValue.bitPattern), to: &encoded)
        case .doubleAttributeType:
            guard let value = value as? NSNumber else { throw StoreMigrationError.invalidMigrationEvidence }
            appendUInt64(value.doubleValue.bitPattern, to: &encoded)
        case .decimalAttributeType:
            guard let value = value as? NSDecimalNumber else { throw StoreMigrationError.invalidMigrationEvidence }
            appendString(value.stringValue, to: &encoded)
        case .dateAttributeType:
            guard let value = value as? Date else { throw StoreMigrationError.invalidMigrationEvidence }
            appendUInt64(value.timeIntervalSince1970.bitPattern, to: &encoded)
        case .UUIDAttributeType:
            guard let value = value as? UUID else { throw StoreMigrationError.invalidMigrationEvidence }
            appendString(value.uuidString.lowercased(), to: &encoded)
        case .URIAttributeType:
            guard let value = value as? URL else { throw StoreMigrationError.invalidMigrationEvidence }
            appendString(value.absoluteString, to: &encoded)
        default:
            throw StoreMigrationError.invalidMigrationEvidence
        }
        return encoded
    }

    private static func appendString(_ value: String, to data: inout Data) {
        appendFrame(Data(value.utf8), to: &data)
    }

    private static func appendFrame(_ value: Data, to data: inout Data) {
        appendUInt64(UInt64(value.count), to: &data)
        data.append(value)
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func sqliteBackup(sourceURL: URL, destinationURL: URL, maximumBytes: UInt64? = nil) throws {
        var source: OpaquePointer?
        var destination: OpaquePointer?
        let sourceStatus = sourceURL.path.withCString {
            sqlite3_open_v2($0, &source, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        }
        guard sourceStatus == SQLITE_OK, let source else {
            if let source { sqlite3_close_v2(source) }
            throw StoreMigrationError.snapshotFailure
        }
        defer { sqlite3_close_v2(source) }
        if let maximumBytes {
            guard sqlite3_exec(source, "BEGIN", nil, nil, nil) == SQLITE_OK,
                  try sqliteImageByteCount(on: source) <= maximumBytes else {
                throw StoreMigrationError.snapshotFailure
            }
        }

        let destinationStatus = destinationURL.path.withCString {
            sqlite3_open_v2($0, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXCLUSIVE | SQLITE_OPEN_FULLMUTEX, nil)
        }
        guard destinationStatus == SQLITE_OK, let destination else {
            if let destination { sqlite3_close_v2(destination) }
            throw StoreMigrationError.snapshotFailure
        }
        defer { sqlite3_close_v2(destination) }

        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw StoreMigrationError.snapshotFailure
        }
        var status = SQLITE_OK
        var attempts = 0
        repeat {
            status = sqlite3_backup_step(backup, -1)
            if status == SQLITE_BUSY || status == SQLITE_LOCKED {
                attempts += 1
                if attempts >= maximumBusySteps { break }
                sqlite3_sleep(1)
            }
        } while status == SQLITE_OK || status == SQLITE_BUSY || status == SQLITE_LOCKED
        let finishStatus = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE, finishStatus == SQLITE_OK else {
            throw StoreMigrationError.snapshotFailure
        }
    }

    /// The caller holds a read transaction for a bound that includes committed WAL pages.
    static func sqliteImageByteCount(on connection: OpaquePointer) throws -> UInt64 {
        func scalar(_ pragma: String) throws -> UInt64 {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(connection, pragma, -1, &statement, nil) == SQLITE_OK,
                  let statement, sqlite3_step(statement) == SQLITE_ROW,
                  let value = UInt64(exactly: sqlite3_column_int64(statement, 0)), value > 0 else {
                throw StoreMigrationError.invalidSnapshot
            }
            return value
        }
        let pages = try scalar("PRAGMA page_count")
        let pageSize = try scalar("PRAGMA page_size")
        let (bytes, overflow) = pages.multipliedReportingOverflow(by: pageSize)
        guard !overflow else { throw StoreMigrationError.invalidSnapshot }
        return bytes
    }

    private static func verifySQLiteIntegrity(at url: URL) throws {
        try validatePrivateRegularFile(url)
        var database: OpaquePointer?
        let status = url.path.withCString { sqlite3_open_v2($0, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) }
        guard status == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw StoreMigrationError.invalidSnapshot
        }
        defer { sqlite3_close_v2(database) }
        var statement: OpaquePointer?
        let prepareStatus = sqlite3_prepare_v2(database, "PRAGMA integrity_check", -1, &statement, nil)
        guard prepareStatus == SQLITE_OK, let statement else {
            throw StoreMigrationError.invalidSnapshot
        }
        defer { sqlite3_finalize(statement) }
        let firstStatus = sqlite3_step(statement)
        let text = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "<nil>"
        let finalStatus = firstStatus == SQLITE_ROW ? sqlite3_step(statement) : firstStatus
        guard firstStatus == SQLITE_ROW, text == "ok", finalStatus == SQLITE_DONE else {
            throw StoreMigrationError.invalidSnapshot
        }
    }

    private static func fileDigest(_ url: URL) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(descriptor) }
        try validatePrivateRegularFileDescriptor(descriptor)
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let baseAddress = bytes.baseAddress else { return -1 }
                return Darwin.read(descriptor, baseAddress, bytes.count)
            }
            if count == 0 { break }
            guard count > 0 else { throw StoreMigrationError.invalidMigrationEvidence }
            let data = Data(buffer[0..<count])
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256Digest(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }

    private static func synchronizeFile(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(descriptor) }
        guard fsync(descriptor) == 0 else { throw StoreMigrationError.invalidMigrationEvidence }
    }

    private static func setProtection(at url: URL, directory: Bool) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: directory ? 0o700 : 0o600]
        for (key, value) in fileProtectionAttributes { attributes[key] = value }
        try FileManager.default.setAttributes(
            attributes,
            ofItemAtPath: url.path
        )
    }

    private static var fileProtectionAttributes: [FileAttributeKey: Any] {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return [:]
        #endif
    }

    private static func validatePrivateDirectory(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(descriptor) }
        try validatePrivateDirectoryDescriptor(descriptor)
    }

    private static func validatePrivateDirectoryDescriptor(_ descriptor: Int32) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFDIR,
              metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o077) == 0 else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
    }

    private static func validatePrivateRegularFile(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw StoreMigrationError.invalidMigrationEvidence }
        defer { _ = Darwin.close(descriptor) }
        try validatePrivateRegularFileDescriptor(descriptor)
    }

    private static func validatePrivateRegularEntry(_ url: URL) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid() else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
    }

    private static func validatePrivateRegularFileDescriptor(_ descriptor: Int32) throws {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_uid == geteuid(),
              (metadata.st_mode & 0o077) == 0 else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
    }
}

private struct PrivateStoreIdentity: Equatable {
    let schemaID: UUID
    let schemaVersion: UInt32
    let installationID: UUID
    let revisionValue: String
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
