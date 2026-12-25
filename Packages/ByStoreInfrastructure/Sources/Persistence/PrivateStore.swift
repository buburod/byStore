import CoreData
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain

private struct PrivateHoldResolutionResult: Sendable {
    let revision: StoreRevision
    let alreadyResolved: Bool
}

/// Resource identities captured from exact owner bindings and immutable journal evidence.
/// These identities support physical inventory enumeration only; current holds, owner
/// authorization, reservations and dispatch receipts remain independent release gates.
struct RecoveryResourceInventorySnapshot: Sendable {
    let ownerBindings: [RecoveryBindingPayload]
    let exactMappedIdentities: [RecoveryPhysicalResourceIdentity]
}

struct PrivateIdentityInventoryEntry: Sendable {
    let report: IdentityReport
    let keyReference: SecretRef?
    let recordRevision: UInt64
}

struct PrivateIdentityInventorySnapshot: Sendable {
    let revision: StoreRevision
    let entries: [PrivateIdentityInventoryEntry]
    let issue: IdentityInventoryIssue?
}

/// Identity owner rows used by the M17 recovery authority. Unlike the public identity list,
/// this recovery-only view includes every durable generation in one exact logical scope.
struct PrivateIdentityRecoveryInventoryEntry: Sendable {
    let report: IdentityReport
    let keyReference: SecretRef?
    let certificateMaterialReference: SecretRef?
    let ownerRevision: StoreRevision
    let keyFingerprint: String
}

struct PrivateIdentityRecoveryLifecycleEntry: Sendable {
    let record: IdentityLifecycleRecord
    let recordRevision: UInt64
    let ownerRevision: StoreRevision
    let keyFingerprint: String
}

struct PrivateIdentityRecoveryInventorySnapshot: Sendable {
    let revision: StoreRevision
    let entries: [PrivateIdentityRecoveryInventoryEntry]
    let lifecycleEntries: [PrivateIdentityRecoveryLifecycleEntry]
    let issue: IdentityInventoryIssue?
}

/// Stateless continuation issued only by the private store after validating the page.
/// The store identity and keyset position are private and are not serialized.
public struct ConfigurationRetainedReferenceInventoryCursor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let revision: StoreRevision
    public let pageSize: Int
    public let scannedRecordCount: UInt64
    public let retainedReferenceCount: UInt64
    fileprivate let storeUUID: UUID
    fileprivate let afterKeyFingerprint: String

    fileprivate init(
        scope: Scope,
        revision: StoreRevision,
        pageSize: Int,
        scannedRecordCount: UInt64,
        retainedReferenceCount: UInt64,
        storeUUID: UUID,
        afterKeyFingerprint: String
    ) {
        self.scope = scope
        self.revision = revision
        self.pageSize = pageSize
        self.scannedRecordCount = scannedRecordCount
        self.retainedReferenceCount = retainedReferenceCount
        self.storeUUID = storeUUID
        self.afterKeyFingerprint = afterKeyFingerprint
    }

    public var description: String { "ConfigurationRetainedReferenceInventoryCursor(<redacted>)" }
    public var debugDescription: String { description }
}

/// The application-owned Core Data boundary for the private M17 v1 SQLite store.
/// Core Data objects and file locations remain inside Infrastructure.
public actor PrivateStore {
    static let codecVersion: Int64 = 1
    /// V2 is the first writer generation that atomically fences physical resource references.
    static let recoveryWriterSchemaVersion: UInt32 = 2
    /// V3 is the first writer that participates in durable owner generation admission.
    static let generationAdmissionWriterSchemaVersion: UInt32 = 3
    /// V4 introduced private provider-registry companion records without changing the V1 codec.
    static let configurationRegistryWriterSchemaVersion: UInt32 = 4
    /// V5 is the first writer that understands durable P18 cleanup records and reservation
    /// settlement. Writers below V5 reject the marker before they can attach to the store.
    static let cleanupWriterSchemaVersion: UInt32 = 5
    /// V6 adds an exact identity-to-protected-key reference record. A V5 writer cannot safely
    /// attach after such a record is committed, so the record type is gated by this version.
    static let identityBindingWriterSchemaVersion: UInt32 = 6
    /// V7 adds durable M06 lifecycle records. A V6 writer cannot safely attach after those rows
    /// exist because it cannot validate their transition or recovery bindings.
    static let identityLifecycleWriterSchemaVersion: UInt32 = 7
    /// V8 understands PKCS#12 staging bindings and protects both staged vault references.
    static let pkcs12StagingWriterSchemaVersion: UInt32 = 8
    /// Current writer protocol used by configuration and recovery mutations.
    static let portalAppIDWriterSchemaVersion: UInt32 = 9
    /// V10 recognizes the narrow certificate journal and its durable physical-resource holds.
    static let portalCertificateWriterSchemaVersion: UInt32 = 10
    /// V11 atomically settles M06 revocation and preserves the signing denial across reopen.
    static let certificateRevocationWriterSchemaVersion: UInt32 = 11
    /// V12 records protected pending account imports and atomically settles them with publication.
    static let accountImportWriterSchemaVersion: UInt32 = 12
    /// V13 recognizes independent M03 selection subjects in the ADR-028 intent and receipt.
    static let accountSelectionWriterSchemaVersion: UInt32 = 13
    /// V14 admits signed-out selection receipts and preserves the new owner invariants on reopen.
    static let ownerContinuityWriterSchemaVersion: UInt32 = 14
    static let configurationWriterSchemaVersion: UInt32 = ownerContinuityWriterSchemaVersion

    static func supportsRecoveryProtocol(_ version: UInt32) -> Bool {
        version == recoveryWriterSchemaVersion || version == generationAdmissionWriterSchemaVersion
            || version == configurationRegistryWriterSchemaVersion || version == cleanupWriterSchemaVersion
            || version == identityBindingWriterSchemaVersion || version == identityLifecycleWriterSchemaVersion
            || version == pkcs12StagingWriterSchemaVersion || version == portalAppIDWriterSchemaVersion
            || version == portalCertificateWriterSchemaVersion || version == certificateRevocationWriterSchemaVersion
            || version == accountImportWriterSchemaVersion || version == accountSelectionWriterSchemaVersion
            || version == ownerContinuityWriterSchemaVersion
    }

    /// Configuration and generation-admission remain available to every supported writer
    /// from the V4 registry through the current writer protocol.
    static func supportsConfigurationRegistry(_ version: UInt32) -> Bool {
        version >= configurationRegistryWriterSchemaVersion && version <= configurationWriterSchemaVersion
    }

    static func supportsCleanupProtocol(_ version: UInt32) -> Bool {
        version >= cleanupWriterSchemaVersion && version <= configurationWriterSchemaVersion
    }
    static let maximumEncodedRecordBytes = 1_048_576
    static let maximumBatchBytes = 16_777_216
    /// Configuration snapshots are immutable revisions.  Keep startup/reopen discovery bounded
    /// while allowing normal long-lived stores to retain substantially more than one settings
    /// page; exceeding this limit fails closed rather than materializing an unbounded result.
    static let maximumConfigurationRows = 100_000
    /// Retained-reference scans inspect at most this many persisted rows per request. A separate
    /// one-row lookahead permits exact-limit inventories to return terminal coverage.
    static let maximumConfigurationInventoryRowsPerPage = 128
    static let currentJournalProcessIncarnation = UUID()

    private let installationID: InstallationID
    private let requiresApplicationOwnerAdmission: Bool
    private var startupAuthority: StoreMigrationAuthority?
    private var applicationStoreMustExist: Bool
    private let injectedRootURL: URL?
    private let fileManager: FileManager
    private let clock: any MonotonicClock
    private let writerAuthorized: Bool
    private let journalProcessIncarnation: UUID
    private let openBarrier: PrivateStoreOpenBarrier?
    private let migrationFaults: StoreMigrationFaultPlan
    private let afterReservationSave: (@Sendable () async throws -> Void)?
    private let afterJournalRecoveryRead: (@Sendable (PrivateJournalRecoveryRow) async -> Void)?
    private var armedFault: PrivateStoreFault
#if DEBUG
    private var accountImportPublicationFault: PrivateStoreFault?
    private var accountSelectionPublicationFault: PrivateStoreFault?
    private var accountSelectionAfterSave: (@Sendable () -> Void)?
#endif
#if DEBUG
    private var pkcs12PublicationTestFault: PKCS12PublicationTestFault?
    private var portalAppIDBeforeSaveForTesting: (@Sendable () -> Void)?
    private var portalAppIDAfterCommitForTesting: (@Sendable () -> Void)?
#endif
    private var container: NSPersistentContainer?
    private var writerContext: NSManagedObjectContext?
    private var activeStoreURL: URL?
    /// Holds the same exclusive lock used during migration for the full lifetime of the
    /// authoritative coordinator. A second process cannot migrate or open another writer.
    private var storeAuthority: StoreMigrationAuthority?
    private var openedSchema: StoreSchema?
    private var readiness: StoreReadiness?
    private var opening = false
    private var openingSchema: StoreSchema?
    private var openWaiters: [PrivateStoreOpenWaiter] = []
    private var openWaiterObservers: [(Int, CheckedContinuation<Void, Never>)] = []

    deinit {
        guard let activeStoreURL else {
            storeAuthority?.close()
            return
        }
        if Self.closePersistentContainer(container, writerContext: writerContext) {
            StoreMigrationCoordinatorRegistry.shared.unregisterOpenCoordinator(for: activeStoreURL)
            storeAuthority?.close()
        } else if let storeAuthority {
            // A coordinator that cannot be detached keeps its lock until process exit.
            StoreMigrationCoordinatorRegistry.shared.retainAuthorityUntilProcessExit(
                storeAuthority,
                for: activeStoreURL
            )
        }
    }

    /// Creates a store rooted in this application installation's Application Support container.
    public init(installationID: InstallationID) {
        self.installationID = installationID
        self.requiresApplicationOwnerAdmission = true
        self.applicationStoreMustExist = false
        self.injectedRootURL = nil
        self.fileManager = .default
        self.clock = PrivateStoreSystemClock()
        self.writerAuthorized = Self.writerRoleIsAuthorized(in: Bundle.main.infoDictionary)
        self.journalProcessIncarnation = Self.currentJournalProcessIncarnation
        self.openBarrier = nil
        self.migrationFaults = .none
        self.afterReservationSave = nil
        self.afterJournalRecoveryRead = nil
        self.armedFault = .none
    }

    static func writerRoleIsAuthorized(in infoDictionary: [String: Any]?) -> Bool {
        guard let marker = infoDictionary?["ByStorePrivateStoreWriter"] as? NSNumber,
              CFGetTypeID(marker) == CFBooleanGetTypeID() else {
            return false
        }
        return marker.boolValue
    }

    /// Test-only constructor for isolated directories and deterministic faults.
    init(
        rootURL: URL,
        installationID: InstallationID,
        fileManager: FileManager = .default,
        clock: any MonotonicClock = PrivateStoreSystemClock(),
        fault: PrivateStoreFault = .none,
        openBarrier: PrivateStoreOpenBarrier? = nil,
        writerAuthorized: Bool = true,
        journalProcessIncarnation: UUID = PrivateStore.currentJournalProcessIncarnation,
        migrationFaults: StoreMigrationFaultPlan = .none,
        afterReservationSave: (@Sendable () async throws -> Void)? = nil,
        afterJournalRecoveryRead: (@Sendable (PrivateJournalRecoveryRow) async -> Void)? = nil,
        applicationStartupAuthority: StoreMigrationAuthority? = nil,
        applicationStoreMustExist: Bool = false
    ) {
        self.installationID = installationID
        self.requiresApplicationOwnerAdmission = applicationStartupAuthority != nil
        self.startupAuthority = applicationStartupAuthority
        self.applicationStoreMustExist = applicationStoreMustExist
        self.injectedRootURL = rootURL
        self.fileManager = fileManager
        self.clock = clock
        self.writerAuthorized = writerAuthorized
        self.journalProcessIncarnation = journalProcessIncarnation
        self.openBarrier = openBarrier
        self.migrationFaults = migrationFaults
        self.afterReservationSave = afterReservationSave
        self.afterJournalRecoveryRead = afterJournalRecoveryRead
        self.armedFault = fault
    }

    @_spi(PrivateStore) public struct ApplicationBinding: Sendable {
        public let store: PrivateStore
        public let schema: StoreSchema
        public let installationID: InstallationID
    }

    /// The app's only production writer bootstrap. The app supplies no path, installation ID,
    /// schema revision, or Keychain value. The existing private row owns the installation identity.
    @_spi(PrivateStore) public static func applicationStartup(clock: any MonotonicClock) throws -> ApplicationBinding {
        guard writerRoleIsAuthorized(in: Bundle.main.infoDictionary) else {
            throw PrivateStoreFailure.make(.userRejected, phase: .acquiring)
        }
        guard let root = applicationSupportURL(fileManager: .default) else {
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        }
        return try applicationStartup(rootURL: root, clock: clock)
    }

    /// The root overload is used by isolated fixtures only. The existing M17 lease is retained
    /// until open consumes it, including across identity read and writer migration.
    static func applicationStartup(
        rootURL: URL, clock: any MonotonicClock, openBarrier: PrivateStoreOpenBarrier? = nil
    ) throws -> ApplicationBinding {
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true,
                                                     attributes: directoryAttributes)
            let authority = try StoreMigrator.acquireApplicationAuthority(in: rootURL)
            let identity = try StoreMigrator.applicationStoreIdentity(authority: authority, model: makeModel())
            let installation = identity?.installation ?? InstallationID(UUID())
            let schemaID = identity?.schema ?? StoreSchemaID(rawValue:
                UUID(uuid: (0x8e, 0x62, 0x77, 0x92, 0x61, 0xc6, 0x48, 0xb9, 0xad, 0x13, 0x7d, 0x95, 0xfa, 0x9a, 0x10, 0x56)))
            let schema = try StoreSchema(id: schemaID, version: configurationWriterSchemaVersion, minimumReadableVersion: 1)
            let store = PrivateStore(rootURL: rootURL, installationID: installation, clock: clock,
                                     openBarrier: openBarrier, applicationStartupAuthority: authority,
                                     applicationStoreMustExist: identity != nil)
            return ApplicationBinding(store: store, schema: schema, installationID: installation)
        } catch StoreMigrationError.lockUnavailable {
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        } catch StoreMigrationError.corruptStore {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        } catch StoreMigrationError.invalidSnapshot {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        } catch {
            switch readiness(for: error, existingStore: true) {
            case .locked(let failure), .corrupt(let failure), .unavailable(let failure): throw failure
            default: throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
            }
        }
    }

    /// Opens the v1 private store. Existing incompatible or unreadable files are never reset.
    public func open(_ schema: StoreSchema) async throws -> StoreReadiness {
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, phase: .acquiring)
        }
        if case .ready(let revision) = readiness, let openedSchema {
            return Self.readiness(for: revision, storedSchema: openedSchema, requestedSchema: schema)
        }
        if let context = writerContext, let openedSchema, readiness != nil {
            return await retryProtectionReadiness(schema, storedSchema: openedSchema, context: context)
        }
        if opening {
            let waiterID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume(throwing: PrivateStoreFailure.make(.cancelled, phase: .acquiring))
                    } else {
                        openWaiters.append(PrivateStoreOpenWaiter(
                            id: waiterID,
                            schema: schema,
                            continuation: continuation
                        ))
                        resumeOpenWaiterObservers()
                    }
                }
            } onCancel: {
                Task { await self.cancelOpenWaiter(waiterID) }
            }
        }

        opening = true
        openingSchema = schema
        await PrivateStoreProcessGate.shared.acquireAdmissionBarrier()
        let result = await openStore(schema)
        await PrivateStoreProcessGate.shared.release()
        if case .ready = result {
            openedSchema = schema
            readiness = result
        } else {
            openedSchema = nil
            readiness = nil
        }
        opening = false
        openingSchema = nil
        let waiters = openWaiters
        openWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.continuation.resume(returning: Self.readiness(
                result,
                openedSchema: schema,
                requestedSchema: waiter.schema
            ))
        }
        resumeOpenWaiterObservers()
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, phase: .acquiring)
        }
        return result
    }

    /// Test synchronization point; production code never waits on waiter counts.
    /// Closes the coordinator before releasing its cross-process storage authority.
    /// The app normally retains its writer for the process lifetime; explicit close exists
    /// for controlled lifecycle transitions and deterministic integration tests.
    public func close() async throws {
        readiness = .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
        await PrivateStoreProcessGate.shared.acquireAdmissionBarrier()
        do {
            if let context = writerContext {
                await context.perform {
                    context.reset()
                }
            }
            guard Self.closePersistentContainer(container, writerContext: writerContext) else {
                throw StoreMigrationError.activeStoreCoordinator
            }
            if let activeStoreURL {
                StoreMigrationCoordinatorRegistry.shared.unregisterOpenCoordinator(for: activeStoreURL)
            }
            activeStoreURL = nil
            writerContext = nil
            container = nil
            openedSchema = nil
            readiness = nil
            let authority = storeAuthority
            storeAuthority = nil
            if let authority {
                await PrivateStoreProcessGate.shared.removeConfigurationGenerationAuthorities(for: authority)
                await PrivateStoreProcessGate.shared.removeReservationAuthority(authority, for: installationID)
            }
            authority?.close()
            await PrivateStoreProcessGate.shared.release()
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        }
    }

    func waitForOpenWaiters(_ count: Int) async {
        guard count > 0, openWaiters.count < count else { return }
        await withCheckedContinuation { continuation in
            openWaiterObservers.append((count, continuation))
        }
    }

    private func cancelOpenWaiter(_ id: UUID) {
        guard let index = openWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = openWaiters.remove(at: index)
        waiter.continuation.resume(throwing: PrivateStoreFailure.make(.cancelled, phase: .acquiring))
        resumeOpenWaiterObservers()
    }

    private func resumeOpenWaiterObservers() {
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for (count, continuation) in openWaiterObservers {
            if openWaiters.count >= count {
                continuation.resume()
            } else {
                remaining.append((count, continuation))
            }
        }
        openWaiterObservers = remaining
    }

    private func retryProtectionReadiness(
        _ requestedSchema: StoreSchema,
        storedSchema: StoreSchema,
        context: NSManagedObjectContext
    ) async -> StoreReadiness {
        do {
            try applyFileProtectionIfPresent(phase: .reopen)
            let installationID = self.installationID
            let revisionValue = try await context.perform {
                try Self.storeMetadataRevision(
                    schema: storedSchema,
                    installationID: installationID,
                    in: context
                )
            }
            let scope = try Scope(installationID: installationID)
            let revision = try StoreRevision(
                schemaID: storedSchema.id,
                schemaVersion: storedSchema.version,
                scope: scope,
                generations: ContextGenerations(),
                value: revisionValue
            )
            let result = Self.readiness(
                for: revision,
                storedSchema: storedSchema,
                requestedSchema: requestedSchema
            )
            if case .ready = result {
                readiness = result
            }
            return result
        } catch let failure as Failure where failure.code == .integrityFailure {
            let result = StoreReadiness.corrupt(failure)
            readiness = result
            return result
        } catch {
            let result = StoreReadiness.unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
            readiness = result
            return result
        }
    }

    private static func readiness(
        for revision: StoreRevision,
        storedSchema: StoreSchema,
        requestedSchema: StoreSchema
    ) -> StoreReadiness {
        guard storedSchema.id == requestedSchema.id else {
            return .unsupportedSchema(actualVersion: storedSchema.version)
        }
        if storedSchema.version == requestedSchema.version {
            return .ready(revision)
        }
        if requestedSchema.version > storedSchema.version,
           requestedSchema.canRead(version: storedSchema.version) {
            return .migrationRequired(actualVersion: storedSchema.version)
        }
        return .unsupportedSchema(actualVersion: storedSchema.version)
    }

    private static func readiness(
        _ result: StoreReadiness,
        openedSchema: StoreSchema,
        requestedSchema: StoreSchema
    ) -> StoreReadiness {
        guard case .ready(let revision) = result else { return result }
        return readiness(for: revision, storedSchema: openedSchema, requestedSchema: requestedSchema)
    }

    /// M06's final handoff fence. Store commits drain resource admissions before modifying
    /// identity rows. The same admission is passed to the protected-file adapter, so a queued
    /// writer cannot interleave between the authoritative read and the irreversible callback.
    func handoffIdentityExport(
        binding: IdentityKeyBindingRecord, lifecycle: IdentityLifecycleRecord,
        expectedRevision: StoreRevision, request: IdentityProtectedTransferRequest,
        lease: ExportLease, recipient: ProtectedIdentityRecipientBinding,
        files: ProtectedFileStore, authorization: FileScope
    ) async throws -> ProtectedIdentityDelivery {
        let scope = request.identity.scope, generations = request.identity.generations, operation = request.operation
        guard case .ready = readiness, let schema = openedSchema, let context = writerContext,
              scope.installationID == installationID,
              lifecycle.kind == (request.purpose == .portableExport ? .portableExport : .protectedKeyCopy),
              lifecycle.purpose == lifecycle.kind.rawValue,
              lifecycle.state == .handoffAuthorized, lifecycle.operation == operation,
              lifecycle.identityID == request.identity.identityID,
              lifecycle.identityRevision == request.identity.identityRevision.rawValue,
              lifecycle.inventoryRevision == request.identity.inventoryRevision.rawValue,
              binding.exportability == .exportable,
              lifecycle.keyReference == binding.keyReference, lifecycle.leaseID == lease.id,
              lifecycle.consentRequestID == request.approval.decisionRequest.id.rawValue,
              lifecycle.protectedFile?.id == lease.stagedOutputID,
              lifecycle.destination == request.protection.destination.rawValue,
              lifecycle.recipientID == request.protection.recipientID else {
            throw PrivateStoreFailure.make(.userRejected, operation: operation, scope: scope)
        }
        try expectedRevision.validate(schema: schema, scope: scope, generations: generations)
        try lease.validate(owner: .identities, protection: request.protection, handoffID: request.destinationAdmission.id,
            operation: operation, scope: scope, generations: generations,
            at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
        let scopeKey = try PrivatePersistenceKey.scope(scope, generations: generations)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let gate = PrivateStoreProcessGate.shared
        let admission = try await gate.beginResourceAdmission(scope: scope, requireLoaded: true)
        do {
            let valid = try await context.perform { () throws -> Bool in
                context.refreshAllObjects()
                let revision = try Self.currentRevision(for: scopeKey, scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes, schema: schema, in: context)
                guard revision == expectedRevision.value else { return false }
                let identity = try Self.readValidatedRecord(key: .identity(request.identity.identityID), owner: .identities,
                    scopeBytes: scopeBytes, generationsBytes: generationsBytes,
                    expectedScopeRevision: revision, schema: schema, in: context)
                let operationRecord = try Self.readValidatedRecord(key: .identityLifecycle(operation), owner: .identities,
                    scopeBytes: scopeBytes, generationsBytes: generationsBytes,
                    expectedScopeRevision: revision, schema: schema, in: context)
                return identity == .identityKeyBinding(binding) && operationRecord == .identityLifecycle(lifecycle)
            }
            guard valid, !Task.isCancelled else {
                throw PrivateStoreFailure.make(Task.isCancelled ? .cancelled : .staleGeneration, operation: operation, scope: scope)
            }
            try request.validate(at: MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds))
            let result = try await files.handoffIdentityExport(lease, authorization: authorization,
                request: request.destinationAdmission.request, binding: recipient, admission: admission)
            await gate.finishResourceAdmission(admission)
            return result
        } catch {
            await gate.finishResourceAdmission(admission)
            throw error
        }
    }

    /// Applies one validated owner batch in a serialized Core Data transaction.
    public func commit(
        _ batch: OwnerMutationBatch,
        expectedRevision: StoreRevision
    ) async throws -> CommitReceipt {
        try await commit(batch, expectedRevision: expectedRevision, configuration: nil)
    }

    /// M06 uses this package-internal admission only after validating a new certificate bundle
    /// through the scoped vault, or while preserving the exact existing association in a
    /// retirement tombstone. Generic M17 owner batches cannot create, rewrite, detach, or remove
    /// a certificate-material association.
    func commitIdentityCertificateMaterialMutation(
        _ plan: OwnerMutationPlan,
        expectedRevision: StoreRevision
    ) async throws -> CommitReceipt {
        guard Self.isIdentityCertificateMaterialMutation(plan) else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        let isImportPublication = plan.mutations.contains {
            if case .upsert(.identityLifecycle(let record)) = $0 {
                return record.kind == .pkcs12Import && record.state == .terminalConfirmed
            }
            return false
        }
#if DEBUG
        let testFault = isImportPublication ? pkcs12PublicationTestFault : nil
        if isImportPublication { pkcs12PublicationTestFault = nil }
        switch testFault {
        case .unknownBeforeSave?: armedFault = .unknownBeforeSave
        case .unknownAfterSave?: armedFault = .unknownAfterSave
        case .saveFailed?: armedFault = .saveFailedBeforeCommit
        default: break
        }
#endif
        let receipt = try await commit(
            .ownerChanges(plan),
            expectedRevision: expectedRevision,
            configuration: nil,
            identityCertificateMaterialAdmission: true
        )
#if DEBUG
        if testFault == .cancelAfterPublication { withUnsafeCurrentTask { $0?.cancel() } }
#endif
        return receipt
    }

    /// M06's nonvisible PKCS#12 lifecycle transitions use the existing owner writer. Generic
    /// owner batches cannot create or change import authority or its protected references.
    func commitPKCS12LifecycleMutation(_ plan: OwnerMutationPlan, expectedRevision: StoreRevision) async throws -> CommitReceipt {
        guard plan.owner == .identities, plan.mutations.count == 1,
              case .upsert(.identityLifecycle(let record)) = plan.mutations[0],
              record.kind == .pkcs12Import, record.operation == plan.operation,
              record.scope == plan.scope, record.generations == plan.generations,
              record.commitBatchID == plan.id, record.state != .terminalConfirmed else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        let receipt = try await commit(.ownerChanges(plan), expectedRevision: expectedRevision, configuration: nil,
                                       identityImportLifecycleAdmission: true)
#if DEBUG
        if record.state == .consentConsumed, pkcs12PublicationTestFault == .cancelAfterConsent {
            pkcs12PublicationTestFault = nil
            withUnsafeCurrentTask { $0?.cancel() }
        }
#endif
        return receipt
    }

    /// Only M06's separately authorized policy operation can change the stored policy.
    /// The transaction below independently fences the exact prior key and identity revision.
    func commitIdentityExportPolicyMutation(_ plan: OwnerMutationPlan, expectedRevision: StoreRevision) async throws -> CommitReceipt {
        guard plan.owner == .identities, plan.mutations.count == 1,
              case .upsert(.identityKeyBinding(let binding)) = plan.mutations[0],
              binding.exportPolicy != nil else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        return try await commit(.ownerChanges(plan), expectedRevision: expectedRevision, configuration: nil,
                                identityExportPolicyAdmission: true)
    }

    /// Only M06's live export operation can publish its lifecycle evidence. The ordinary
    /// owner batch cannot create, replace, or remove that evidence.
    func commitIdentityExportLifecycleMutation(_ plan: OwnerMutationPlan, expectedRevision: StoreRevision) async throws -> CommitReceipt {
        guard plan.owner == .identities, plan.mutations.count == 1,
              case .upsert(.identityLifecycle(let record)) = plan.mutations[0],
              [.portableExport, .protectedKeyCopy].contains(record.kind), record.operation == plan.operation,
              record.scope == plan.scope, record.generations == plan.generations,
              record.commitBatchID == plan.id else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        return try await commit(.ownerChanges(plan), expectedRevision: expectedRevision, configuration: nil,
                                identityExportLifecycleAdmission: true)
    }

    /// The M02 writer supplies the installation checkpoint captured before it observed owner
    /// generations or read the configuration base. A scope CAS alone cannot detect a durable
    /// account, device, or transfer write under another scope.
    func commitConfiguration(
        _ plan: OwnerMutationPlan,
        expectedRevision: StoreRevision,
        observedStoreRevision: StoreRevision,
        requestDigest: String,
        applicationMetadataOnly: Bool = false
    ) async throws -> CommitReceipt {
        let snapshots = plan.mutations.compactMap { mutation -> ConfigSnapshot? in
            guard case .upsert(.configuration(let snapshot)) = mutation else { return nil }
            return snapshot
        }
        let retained = plan.mutations.compactMap { mutation -> ConfigurationRetainedReference? in
            guard case .upsert(.configurationRetention(let reference)) = mutation else { return nil }
            return reference
        }
        guard plan.owner == .configuration,
              snapshots.count == 1, retained.count <= 1,
              snapshots.count + retained.count == plan.mutations.count,
              snapshots[0].revision.rawValue > 0,
              (snapshots[0].scope.kind == .global) == (snapshots[0].providerRegistry != nil),
              plan.operation.attemptID.rawValue == plan.id,
              retained.allSatisfy({ $0.id == plan.id && $0.state == .retained }),
              !applicationMetadataOnly || (retained.isEmpty && snapshots.first?.scope.kind == .global
                  && snapshots.first?.applicationLaunchState != nil),
              PrivatePersistenceKey.isFingerprint(requestDigest) else {
            throw PrivateStoreFailure.make(.invalidInput, operation: plan.operation, scope: plan.scope)
        }
        let registrations = try await prepareConfigurationGenerationAdmission(
            at: observedStoreRevision, scope: plan.scope, generations: plan.generations,
            requireBothOwners: requiresApplicationOwnerAdmission && !applicationMetadataOnly
        )
        return try await commit(
            .ownerChanges(plan),
            expectedRevision: expectedRevision,
            configuration: ConfigurationCommitAdmission(
                storeRevision: observedStoreRevision, requestDigest: requestDigest, registrations: registrations,
                snapshotID: snapshots[0].id, providerRegistry: snapshots[0].providerRegistry,
                applicationMetadataSnapshot: applicationMetadataOnly ? snapshots[0] : nil
            )
        )
    }

    private struct ConfigurationCommitAdmission: Sendable {
        let storeRevision: StoreRevision
        let requestDigest: String
        let registrations: [UUID]
        let snapshotID: ConfigSnapshotID
        let providerRegistry: ProviderRegistrySnapshot?
        let applicationMetadataSnapshot: ConfigSnapshot?
    }

    private struct ProviderCommitAdmission: Sendable {
        let storeRevision: StoreRevision
        let files: [ProtectedFileReference]
        let fileStore: ProtectedFileStore?
        let deadline: MonotonicDeadline
    }

    private struct PortalAppIDCommitAdmission: Sendable {
        let storeRevision: StoreRevision
        let registrations: [UUID]
        let transition: PortalAppIDTransition
    }

    /// The M03 durable generation checkpoint fences M05's local cache transaction. A lease
    /// checked by the repository alone cannot protect the interval before the writer saves.
    func commitPortalAppIDMutation(_ plan: OwnerMutationPlan, transition: PortalAppIDTransition,
                                   expectedRevision: StoreRevision) async throws -> CommitReceipt {
        guard plan.owner == .portal, plan.mutations.count == 1,
              case .upsert(.portalAppID(let record)) = plan.mutations[0],
              record.scope.scope == plan.scope, record.scope.generations == plan.generations else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        let checkpoint = try await configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil,
              let account = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts }),
              account.intent.proposed.scope == plan.scope,
              account.intent.proposed.generations == plan.generations else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: plan.operation, scope: plan.scope)
        }
        let registrations = try await prepareConfigurationGenerationAdmission(
            at: checkpoint.storeRevision, scope: plan.scope, generations: plan.generations
        )
        return try await commit(.ownerChanges(plan), expectedRevision: expectedRevision, configuration: nil,
            portalAppIDAdmission: PortalAppIDCommitAdmission(storeRevision: checkpoint.storeRevision,
                registrations: registrations, transition: transition))
    }

    private func commit(
        _ batch: OwnerMutationBatch,
        expectedRevision: StoreRevision,
        configuration: ConfigurationCommitAdmission?,
        generationDispatch: ConfigurationGenerationDispatch? = nil,
        identityCertificateMaterialAdmission: Bool = false,
        identityImportLifecycleAdmission: Bool = false,
        identityExportLifecycleAdmission: Bool = false,
        identityExportPolicyAdmission: Bool = false,
        portalAppIDAdmission: PortalAppIDCommitAdmission? = nil,
        accountImportAdmission: AccountImportAdmission? = nil,
        providerAdmission: ProviderCommitAdmission? = nil
    ) async throws -> CommitReceipt {
        guard case .ready = readiness,
              let schema = openedSchema,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        guard batch.scope.installationID == installationID else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
        }
        if case .transfer = batch, schema.version < Self.identityBindingWriterSchemaVersion {
            throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        if case .ownerChanges(let plan) = batch {
            let containsPortalAppID = plan.mutations.contains {
                if case .portalAppID = $0.key { return true }
                return false
            }
            guard !containsPortalAppID || (portalAppIDAdmission != nil && schema.version >= Self.portalAppIDWriterSchemaVersion) else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            // Legacy App ID pages are readable, but new App ID cache writes must use the
            // natural-key lifecycle path. Other Portal snapshot kinds keep their existing behavior.
            if schema.version >= Self.portalAppIDWriterSchemaVersion && plan.mutations.contains(where: {
                if case .portalSnapshot(_, .appID, _) = $0.key { return true }
                return false
            }) {
                throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
            }
            let containsImport = plan.mutations.contains {
                if case .upsert(.identityLifecycle(let record)) = $0 { return record.kind == .pkcs12Import }
                return false
            }
            guard !containsImport || identityCertificateMaterialAdmission || identityImportLifecycleAdmission else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            let containsExport = plan.mutations.contains {
                if case .upsert(.identityLifecycle(let record)) = $0 { return [.portableExport, .protectedKeyCopy].contains(record.kind) }
                return false
            }
            guard !containsExport || identityExportLifecycleAdmission else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            if identityCertificateMaterialAdmission {
                guard Self.isIdentityCertificateMaterialMutation(plan) else {
                    throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                }
            } else if !identityExportPolicyAdmission && plan.mutations.contains(where: Self.proposesCertificateMaterialAssociation) {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            let containsKeyBinding = plan.mutations.contains {
                if case .upsert(.identityKeyBinding) = $0 { return true }
                return false
            }
            let containsLifecycle = plan.mutations.contains {
                if case .upsert(.identityLifecycle) = $0 { return true }
                return false
            }
            let containsPKCS12Staging = plan.mutations.contains {
                if case .upsert(.identityLifecycle(let record)) = $0 { return record.kind == .pkcs12Import }
                return false
            }
            if (containsKeyBinding && schema.version < Self.identityBindingWriterSchemaVersion)
                || (containsLifecycle && schema.version < Self.identityLifecycleWriterSchemaVersion)
                || (containsPKCS12Staging && schema.version < Self.pkcs12StagingWriterSchemaVersion) {
                throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
            }
        }
        try expectedRevision.validate(schema: schema, scope: batch.scope, generations: batch.generations)
        if let configuration {
            guard Self.supportsConfigurationRegistry(schema.version) else {
                throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
            }
            try configuration.storeRevision.validate(
                schema: schema,
                scope: Scope(installationID: installationID),
                generations: ContextGenerations()
            )
        } else if case .ownerChanges(let plan) = batch, plan.owner == .configuration,
                  Self.supportsRecoveryProtocol(schema.version) || plan.mutations.contains(where: {
                      if case .configurationRetention = $0.key { return true }
                      return false
                  }) {
            throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
        }
        if Self.supportsConfigurationRegistry(schema.version),
           ConfigurationGenerationOwner.responsible(for: batch) != nil {
            guard let generationDispatch, generationDispatch.intent.permits(batch) else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        } else if generationDispatch != nil {
            throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
        }
        if case .transfer(let promotion) = batch {
            guard promotion.account.account.status == .verified,
                  promotion.account.account.verifiedIdentity != nil else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            guard promotion.expectedStoreRevision == expectedRevision else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
            }
            if schema.version >= Self.accountImportWriterSchemaVersion {
                guard let admission = accountImportAdmission,
                      promotion.source.pendingReference == admission.candidate,
                      promotion.account.account.verifiedIdentity == admission.authenticatedIdentity,
                      promotion.account.scope == admission.authenticatedScope,
                      promotion.provider.destinationScope.revision == admission.provider else {
                    throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                }
            } else if accountImportAdmission != nil || promotion.source.pendingReference != nil {
                throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        } else if accountImportAdmission != nil {
            throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
        } else if schema.version >= Self.accountImportWriterSchemaVersion, case .ownerChanges(let plan) = batch,
                  plan.owner == .accounts, plan.mutations.contains(where: {
                      guard case .upsert(.account(let record)) = $0 else { return false }
                      return record.status == .unverified || record.verifiedIdentity == nil
                  }) {
            throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
        }
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, operation: batch.operation, scope: batch.scope)
        }

        let encodedMutations = try PrivateOwnerMutationCodec.encode(batch, configurationDigest: configuration?.requestDigest)
        guard encodedMutations.totalBytes <= Self.maximumBatchBytes else {
            throw PrivateStoreFailure.make(.invalidInput, operation: batch.operation, scope: batch.scope)
        }
        let scopedKey = try PrivatePersistenceKey.scope(
            batch.scope,
            generations: batch.generations
        )
        let scopeBytes = try PrivatePersistenceKey.encode(batch.scope)
        let generationsBytes = try PrivatePersistenceKey.encode(batch.generations)
        let operationBytes = try PrivatePersistenceKey.encode(batch.operation)
        let nextRevision = try expectedRevision.successor()
        let commitIdentity = try PrivateCommitIdentityBuilder.make(
            batch: batch,
            expectedRevision: expectedRevision,
            schema: schema,
            encodedBatch: encodedMutations,
            providerFiles: providerAdmission?.files ?? []
        )
        if let selection = generationDispatch?.intent.accountSelection,
           selection.commitFingerprint != commitIdentity.mutationDigest {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
        }
        let installationID = self.installationID
        let processStoreIdentity = self.processStoreIdentity
        let monotonicClock = self.clock
        switch batch {
        case .ownerChanges(let ownerPlan):
            guard encodedMutations.mutations.allSatisfy({
                $0.ownerCode == PrivatePersistenceKey.ownerCode(ownerPlan.owner)
            }) else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        case .transfer:
            let transferOwners: Set<Int16> = [
                PrivatePersistenceKey.ownerCode(.accounts),
                PrivatePersistenceKey.ownerCode(.anisette),
                PrivatePersistenceKey.ownerCode(.identities)
            ]
            guard !encodedMutations.mutations.isEmpty,
                  encodedMutations.mutations.allSatisfy({ mutation in
                      guard transferOwners.contains(mutation.ownerCode) else { return false }
                      if case .upsert = mutation.action { return true }
                      return false
                  }) else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        }

        do {
            try applyFileProtectionIfPresent(phase: .beforeCommit)
        } catch {
            throw PrivateStoreFailure.make(
                .persistenceFailure,
                operation: batch.operation,
                scope: batch.scope,
                certainty: .unavailable,
                phase: .committing
            )
        }

#if DEBUG
        if accountImportAdmission != nil, let fault = accountImportPublicationFault {
            accountImportPublicationFault = nil
            armedFault = fault
        }
        let afterSelectionSave = generationDispatch?.intent.accountSelection == nil ? nil : accountSelectionAfterSave
        if generationDispatch?.intent.accountSelection != nil {
            if let fault = accountSelectionPublicationFault { armedFault = fault }
            accountSelectionPublicationFault = nil
            accountSelectionAfterSave = nil
        }
#endif
        if armedFault == .diskFullBeforeSave {
            armedFault = .none
            throw PrivateStoreFailure.make(
                .persistenceFailure,
                operation: batch.operation,
                scope: batch.scope
            )
        }
        let unknownBeforeSave = armedFault == .unknownBeforeSave
        if unknownBeforeSave { armedFault = .none }
        let saveFailedBeforeCommit = armedFault == .saveFailedBeforeCommit
        if saveFailedBeforeCommit { armedFault = .none }
        let unknownAfterSave = armedFault == .unknownAfterSave
        if unknownAfterSave { armedFault = .none }
        let failAfterFirstMutation = armedFault == .failAfterFirstMutation
        if failAfterFirstMutation { armedFault = .none }

#if DEBUG
        let portalBeforeSave = portalAppIDAdmission == nil ? nil : portalAppIDBeforeSaveForTesting
        let portalAfterCommit = portalAppIDAdmission == nil ? nil : portalAppIDAfterCommitForTesting
        if portalAppIDAdmission != nil {
            portalAppIDBeforeSaveForTesting = nil
            portalAppIDAfterCommitForTesting = nil
        }
#endif
        let processGate = PrivateStoreProcessGate.shared
        await processGate.acquireAdmissionBarrier()
        if let registrations = configuration?.registrations ?? portalAppIDAdmission?.registrations ?? generationDispatch.map({ [$0.registrationToken] }),
           !(await processGate.hasConfigurationGenerationAuthorities(registrations, store: processStoreIdentity)) {
            await processGate.release()
            throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        if let admission = providerAdmission, !admission.files.isEmpty {
            do {
                guard let files = admission.fileStore else {
                    throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
                }
                let fence = try await processGate.providerFileObservationFence(scope: batch.scope)
                try await files.verifyProviderCommitments(
                    admission.files, deadline: admission.deadline, operation: batch.operation, admission: fence
                )
            } catch {
                await processGate.release()
                throw error
            }
        }
        // Core Data executes on its own queue. Carry cancellation across that boundary
        // until the save begins, as for the generation-admission writer.
        let portalCancellation = ConfigurationGenerationCancellation()
        let outcome = await withTaskCancellationHandler {
          await context.perform {
            if Task.isCancelled || ((portalAppIDAdmission != nil || generationDispatch?.intent.accountSelection != nil || providerAdmission != nil)
                && portalCancellation.isCancelled) {
                return PrivateStoreSaveOutcome.cancelled
            }
            var saveAttempted = false
            do {
                context.refreshAllObjects()
                let storeRevision = try Self.storeMetadataRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                if let configuration, configuration.storeRevision.value != storeRevision {
                    return PrivateStoreSaveOutcome.stale
                }
                if let portalAppIDAdmission, portalAppIDAdmission.storeRevision.value != storeRevision {
                    return .stale
                }
                if let providerAdmission, providerAdmission.storeRevision.value != storeRevision {
                    return .stale
                }
                if let proposed = configuration?.applicationMetadataSnapshot {
                    // The M01 launch-state path may preserve existing preferences while owner
                    // admission is unavailable. Check this against the committed base under CAS.
                    let saved = try Self.latestConfigurationInWriter(
                        proposed.scope, schema: schema, installationID: installationID,
                        scopeBytes: scopeBytes, context: context
                    )
                    guard proposed.settings == (saved?.settings ?? []),
                          proposed.compatibilityEntries == (saved?.compatibilityEntries ?? []),
                          proposed.providerRegistry == (saved?.providerRegistry ?? .empty) else {
                        throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                    }
                }
                var generationAdmission: ConfigurationGenerationAdmissionState?
                if configuration != nil || generationDispatch != nil || portalAppIDAdmission != nil {
                    let state = try ConfigurationGenerationAdmissionStorage.read(
                        schema: schema, installation: installationID, storeRevision: storeRevision, in: context
                    )
                    if (configuration != nil || portalAppIDAdmission != nil), state.pending != nil {
                        throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
                    }
                    if let dispatch = generationDispatch {
                        guard state.pending?.intent == dispatch.intent,
                              state.pending?.dispatchRevision == dispatch.revision,
                              state.pending?.phase == .dispatched else {
                            return .stale
                        }
                        try ConfigurationGenerationAdmissionStorage.validateAccountGenerationLineage(
                            for: dispatch.intent, schema: schema, maximumRevision: storeRevision, in: context
                        )
                        generationAdmission = state
                    }
                }
                let currentRevision = try Self.currentRevision(
                    for: scopedKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                let priorCommit = try Self.readCommitLedger(
                    scopeKey: scopedKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    in: context
                )
                if currentRevision > expectedRevision.value,
                   let priorCommit,
                   priorCommit.batchID == commitIdentity.batchID,
                   priorCommit.operation == commitIdentity.operation,
                   priorCommit.expectedRevision == commitIdentity.expectedRevision,
                   priorCommit.resultingRevision == currentRevision,
                   priorCommit.mutationDigest == commitIdentity.mutationDigest {
                    if generationDispatch != nil, generationAdmission?.pending?.ownerCommit?.matches(batch, ledger: priorCommit) != true {
                        return .stale
                    }
                    return .reconciledAfterCommit
                }
                guard currentRevision == expectedRevision.value else {
                    return .stale
                }
                if priorCommit?.batchID == commitIdentity.batchID || generationAdmission?.pending?.ownerCommit != nil {
                    return .duplicateBatchIdentity
                }
                if let generationDispatch, generationDispatch.deadline.isExpired(at: monotonicClock.now()) {
                    throw PrivateStoreFailure.make(.deadlineExceeded, operation: batch.operation, scope: batch.scope)
                }
                try batch.validate(expectedRevision: expectedRevision, at: monotonicClock.now())
                var accountImportRecord: AccountImportRecord?
                if let admission = accountImportAdmission, let intent = generationDispatch?.intent,
                   case .transfer(let promotion) = batch {
                    guard !admission.deadline.isExpired(at: monotonicClock.now()),
                          intent.pendingImportOperation == promotion.operation,
                          intent.operation.attemptID.rawValue == admission.destinationDecision.rawValue,
                          intent.expectedStoreRevision == admission.observedStoreRevision.value,
                          admission.observedStoreRevision.schemaID == schema.id,
                          admission.observedStoreRevision.schemaVersion == schema.version,
                          admission.observedStoreRevision.scope == (try Scope(installationID: installationID)),
                          admission.observedStoreRevision.generations == ContextGenerations(),
                          intent.proposed.generations == promotion.destinationGenerations,
                          intent.proposed.scope == promotion.destinationScope else {
                        throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                    }
                    accountImportRecord = try Self.requirePendingAccountImport(
                        admission: admission, promotion: promotion, maximumRevision: storeRevision, in: context
                    )
                }
                if case .transfer(let promotion) = batch {
                    try Self.validateTransferExpectedRecords(
                        promotion,
                        scopeBytes: scopeBytes,
                        generationsBytes: generationsBytes,
                        expectedScopeRevision: currentRevision,
                        schema: schema,
                        accountGenerationTransition: generationDispatch?.intent,
                        in: context
                    )
                }

                if let intent = generationDispatch?.intent, intent.localAccountCAS == true {
                    try Self.validateAccountChanges(encodedMutations.mutations, batch: batch, in: context)
                    if intent.accountSelection != nil {
                        try Self.validateAccountSelectionMutation(intent, batch: batch, schema: schema, in: context)
                    } else if schema.version >= Self.accountSelectionWriterSchemaVersion,
                              case .ownerChanges = batch, let source = intent.previous.scope.accountID,
                              intent.proposed.scope.accountID != source {
                        throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                    }
                }
                if schema.version >= Self.ownerContinuityWriterSchemaVersion {
                    try Self.validateProviderStateUniqueness(encodedMutations.mutations, batch: batch, in: context)
                }
                if accountImportRecord != nil {
                    try Self.validateIdentityFingerprintUniqueness(
                        encodedMutations, batch: batch, scopeBytes: scopeBytes, schema: schema, in: context
                    )
                }
                var portalValidation: PortalAppIDValidatedTransition?
                if let admission = portalAppIDAdmission, case .ownerChanges(let plan) = batch {
                    portalValidation = try Self.validatePortalAppIDTransition(plan: plan,
                        transition: admission.transition, schema: schema, now: monotonicClock.now(), in: context)
                }

                if case .ownerChanges(let ownerPlan) = batch {
                    if ownerPlan.owner == .identities {
                        try Self.validateIdentityFingerprintUniqueness(
                            encodedMutations, batch: batch, scopeBytes: scopeBytes, schema: schema, in: context
                        )
                    }
                    for mutation in encodedMutations.mutations where mutation.key.owner == .identities {
                        if case .identityLifecycle = mutation.key,
                           !identityCertificateMaterialAdmission && !identityImportLifecycleAdmission && !identityExportLifecycleAdmission && !identityExportPolicyAdmission,
                           case .identityLifecycle(let existing)? = try Self.readValidatedRecord(
                               key: mutation.key, fingerprint: mutation.keyFingerprint, owner: .identities,
                               scopeBytes: scopeBytes, generationsBytes: generationsBytes,
                               expectedScopeRevision: currentRevision, schema: schema,
                               accountGenerationTransition: generationDispatch?.intent, in: context
                           ), [.pkcs12Import, .portableExport, .protectedKeyCopy].contains(existing.kind) {
                            // Removing or replacing this evidence would orphan protected material
                            // and could allow it to be published without the import admission.
                            throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                        }
                        guard case .identity = mutation.key else { continue }
                        let existing = try Self.readValidatedRecord(
                            key: mutation.key,
                            fingerprint: mutation.keyFingerprint,
                            owner: mutation.key.owner,
                            scopeBytes: scopeBytes,
                            generationsBytes: generationsBytes,
                            expectedScopeRevision: currentRevision,
                            schema: schema,
                            accountGenerationTransition: generationDispatch?.intent,
                            in: context
                        )
                        let existingHasCertificateMaterial: Bool
                        if case .identityKeyBinding(let binding)? = existing {
                            existingHasCertificateMaterial = binding.certificateMaterialReference != nil
                        } else {
                            existingHasCertificateMaterial = false
                        }
                        let proposedHasCertificateMaterial: Bool
                        if case .upsert(let payload) = mutation.action,
                           case .identityKeyBinding(let binding) = try PrivateOwnerRecordCodec.decode(
                               typeCode: payload.recordTypeCode,
                               version: payload.version,
                               payload: payload.data
                           ) {
                            proposedHasCertificateMaterial = binding.certificateMaterialReference != nil
                        } else {
                            proposedHasCertificateMaterial = false
                        }
                        if (existingHasCertificateMaterial || proposedHasCertificateMaterial)
                            && !identityCertificateMaterialAdmission && !identityExportPolicyAdmission {
                            throw PrivateStoreFailure.make(
                                .userRejected,
                                operation: batch.operation,
                                scope: batch.scope
                            )
                        }
                        let existingBinding: IdentityKeyBindingRecord?
                        if case .identityKeyBinding(let value)? = existing { existingBinding = value } else { existingBinding = nil }
                        let proposedBinding: IdentityKeyBindingRecord?
                        if case .upsert(let payload) = mutation.action,
                           case .identityKeyBinding(let value) = try PrivateOwnerRecordCodec.decode(
                               typeCode: payload.recordTypeCode, version: payload.version, payload: payload.data
                           ) { proposedBinding = value } else { proposedBinding = nil }
                        if identityExportPolicyAdmission {
                            guard let before = existingBinding, let after = proposedBinding,
                                  let policy = after.exportPolicy else {
                                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                            }
                            let (identityRevision, identityOverflow) = before.identity.revision.rawValue.addingReportingOverflow(1)
                            let (policyRevision, policyOverflow) = (before.exportPolicy?.revision ?? 0).addingReportingOverflow(1)
                            guard !identityOverflow, !policyOverflow,
                                  after.identity.revision.rawValue == identityRevision,
                                  try before.identity.revised(to: after.identity.revision) == after.identity,
                                  before.keyReference == after.keyReference,
                                  before.certificateMaterialReference == after.certificateMaterialReference,
                                  policy.revision == policyRevision,
                                  policy.authorizedIdentityRevision == identityRevision,
                                  before.exportability != policy.state else {
                                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                            }
                        } else {
                            guard proposedBinding?.exportPolicy == existingBinding?.exportPolicy else {
                                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                            }
                        }
                        if let binding = proposedBinding {
                            if existingBinding?.keyReference != binding.keyReference
                                || existingBinding?.certificateMaterialReference != binding.certificateMaterialReference {
                                try Self.validateStagedImportPublication(binding, plan: ownerPlan,
                                    admitted: identityCertificateMaterialAdmission, scopeBytes: scopeBytes,
                                    generationsBytes: generationsBytes, revision: currentRevision, schema: schema, in: context)
                            }
                        }
                    }
                }

                let recovery = try Self.readRecoveryRows(
                    schema: schema, installationID: installationID, revision: storeRevision, in: context
                )
                if generationDispatch?.intent.localAccountCAS == true,
                   encodedMutations.mutations.contains(where: { mutation in
                       guard case .account(let id) = mutation.key, case .remove = mutation.action else { return false }
                       return recovery.accountImports.values.contains {
                           $0.scope.accountID == id && ($0.phase == .preparing || $0.phase == .pending)
                       }
                   }) {
                    throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                }
                let pendingImportKeys = recovery.accountImports.values.compactMap { record in
                    record.phase == .published ? nil : record.stagedSigningKey.flatMap(RecoveryPhysicalResourceIdentity.from)
                }
                for mutation in encodedMutations.mutations where Self.supportsRecoveryProtocol(schema.version) {
                    let existing: OwnerStoreRecord?
                    if let portalValidation {
                        existing = portalValidation.prior.map(OwnerStoreRecord.portalAppID)
                    } else {
                        existing = try Self.readValidatedRecord(
                            key: mutation.key,
                            fingerprint: mutation.keyFingerprint,
                            owner: mutation.key.owner,
                            scopeBytes: scopeBytes,
                            generationsBytes: generationsBytes,
                            expectedScopeRevision: currentRevision,
                            schema: schema,
                            accountGenerationTransition: generationDispatch?.intent,
                            in: context
                        )
                    }
                    if let existing {
                        try Self.validateRecoveryAdmission(
                            existing.recoveryReferenceIndex,
                            reservations: recovery.identities,
                            operation: batch.operation,
                            scope: batch.scope
                        )
                    }
                    if case .remove = mutation.action, mutation.key.owner == .anisette,
                       recovery.ownerBindings.contains(where: {
                           $0.holder == .anisette && $0.sourceRecordDigest == mutation.keyFingerprint
                       }) {
                        throw PrivateStoreFailure.make(.conflictingIdentity, operation: batch.operation, scope: batch.scope)
                    }
                    var proposedReferences: RecoveryOwnerReferenceIndex
                    let providerFiles = providerAdmission?.files ?? []
                    let providerIdentities = try providerFiles.map { file in
                        guard let identity = RecoveryPhysicalResourceIdentity.from(file) else {
                            throw PrivateStoreFailure.make(.invalidInput, operation: batch.operation, scope: batch.scope)
                        }
                        return identity
                    }
                    if case .upsert(let payload) = mutation.action {
                        let proposed = try PrivateOwnerRecordCodec.decode(
                            typeCode: payload.recordTypeCode,
                            version: payload.version,
                            payload: payload.data
                        )
                        if case .identity(let id) = mutation.key, let retired = recovery.settledPortalIdentities[id] {
                            let report: IdentityReport
                            switch proposed {
                            case .identity(let value): report = value
                            case .identityKeyBinding(let value): report = value.identity
                            default:
                                throw PrivateStoreFailure.make(.invariantViolation, operation: batch.operation, scope: batch.scope)
                            }
                            guard report.signingKey == retired.signingKey,
                                  report.scope == retired.scope, report.generations == retired.identityGenerations,
                                  report.lifecycleStatus == .revoked || report.lifecycleStatus == .deleted else {
                                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                            }
                        }
                        proposedReferences = proposed.recoveryReferenceIndex
                        if !providerIdentities.isEmpty {
                            guard case .provider = proposed else {
                                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                            }
                            let existingBindings = recovery.ownerBindings
                            if providerIdentities.contains(where: { identity in
                                existingBindings.contains {
                                    $0.identity.conflicts(with: identity) && $0.sourceRecordDigest != mutation.keyFingerprint
                                }
                            }) {
                                throw PrivateStoreFailure.make(.conflictingIdentity, operation: batch.operation, scope: batch.scope)
                            }
                            proposedReferences.references.formUnion(providerIdentities)
                        }
                        if case .identity = mutation.key, accountImportRecord == nil,
                           proposedReferences.references.contains(where: { proposed in
                               pendingImportKeys.contains { $0.conflicts(with: proposed) }
                           }) {
                            throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                        }
                        try Self.validateRecoveryAdmission(
                            proposedReferences,
                            reservations: recovery.identities,
                            operation: batch.operation,
                            scope: batch.scope
                        )
                    } else {
                        proposedReferences = RecoveryOwnerReferenceIndex()
                    }
                    try Self.replaceRecoveryBindings(
                        for: mutation.keyFingerprint,
                        holder: mutation.key.owner,
                        identities: Array(proposedReferences.references),
                        sourceScope: batch.scope,
                        sourceGenerations: batch.generations,
                        operation: batch.operation,
                        revision: nextRevision.value,
                        keepSuperseded: mutation.key.owner == .anisette,
                        providerFiles: providerFiles,
                        in: context
                    )
                }

                for (index, mutation) in encodedMutations.mutations.enumerated() {
                    try Self.apply(
                        mutation,
                        scopeBytes: scopeBytes,
                        generationsBytes: generationsBytes,
                        operationBytes: operationBytes,
                        expectedScopeRevision: currentRevision,
                        requireInsert: configuration != nil,
                        schema: schema,
                        accountGenerationTransition: generationDispatch?.intent,
                        portalAppIDPreviousGenerations: portalValidation?.previousGenerations,
                        in: context
                    )
                    if failAfterFirstMutation && index == 0 {
                        throw PrivateStoreFailure.make(
                            .persistenceFailure,
                            operation: batch.operation,
                            scope: batch.scope
                        )
                    }
                }

                if let configuration, let providerRegistry = configuration.providerRegistry {
                    try Self.writeProviderRegistryCompanion(
                        snapshotID: configuration.snapshotID,
                        registry: providerRegistry,
                        scope: batch.scope,
                        generations: batch.generations,
                        operation: batch.operation,
                        // Configuration snapshots are immutable insert-only records; OwnerRecord
                        // revisions start at one and never advance with later scope transactions.
                        recordRevision: 1,
                        in: context
                    )
                }

                try Self.writeRevision(
                    nextRevision,
                    key: scopedKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    in: context
                )
                if var state = generationAdmission, var pending = state.pending {
                    let (revision, overflow) = storeRevision.addingReportingOverflow(1)
                    guard !overflow else { throw PrivateStoreFailure.make(.invariantViolation) }
                    pending.ownerCommit = ConfigurationGenerationCommitWitness(
                        batchID: commitIdentity.batchID, scope: batch.scope, generations: batch.generations,
                        scopedRevision: nextRevision.value, storeRevision: revision,
                        mutationDigest: commitIdentity.mutationDigest
                    )
                    state.pending = pending
                    try state.advance(to: revision)
                    try ConfigurationGenerationAdmissionStorage.write(state, in: context)
                    if var accountImportRecord {
                        accountImportRecord.phase = .published
                        accountImportRecord.publication = pending.ownerCommit
                        accountImportRecord.publicationDecisionID = accountImportAdmission?.destinationDecision
                        accountImportRecord.revision = revision
                        try Self.writeAccountImport(accountImportRecord, in: context)
                    }
                }
                try Self.incrementStoreRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                try Self.writeCommitLedger(
                    commitIdentity,
                    scopeKey: scopedKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    in: context
                )
#if DEBUG
                portalBeforeSave?()
#endif
                if Task.isCancelled || ((portalAppIDAdmission != nil || generationDispatch?.intent.accountSelection != nil || providerAdmission != nil)
                && portalCancellation.isCancelled) {
                    context.rollback()
                    return .cancelled
                }
                if let generationDispatch, generationDispatch.deadline.isExpired(at: monotonicClock.now()) {
                    throw PrivateStoreFailure.make(.deadlineExceeded, operation: batch.operation, scope: batch.scope)
                }
                if configuration != nil || generationDispatch != nil || portalAppIDAdmission != nil || providerAdmission != nil {
                    // File/owner evidence and the request expire at the same writer boundary.
                    let now = monotonicClock.now()
                    try batch.validate(expectedRevision: expectedRevision, at: now)
                    if let admission = portalAppIDAdmission {
                        switch admission.transition {
                        case .observe(let observation, _), .restore(let observation, _):
                            try observation.snapshot.validate(query: observation.query, session: observation.session, at: now)
                        case .tombstone(_, let authorization):
                            try authorization.session.validate(scope: authorization.session.scope, purpose: .portalRead, at: now)
                        }
                    }
                }
                if saveFailedBeforeCommit {
                    context.rollback()
                    context.refreshAllObjects()
                    return .failedBeforeSave(PrivateStoreFailure.make(
                        .persistenceFailure,
                        operation: batch.operation,
                        scope: batch.scope,
                        certainty: .unavailable,
                        phase: .committing
                    ))
                }
                if unknownBeforeSave {
                    context.rollback()
                    context.refreshAllObjects()
                    return .unknownBeforeCommit
                }
                saveAttempted = true
                if unknownAfterSave {
                    try context.save()
                    return .unknownAfterCommit
                }
                try context.save()
                return .committed
            } catch let transactionError {
                context.rollback()
                context.refreshAllObjects()
                if !saveAttempted, configuration != nil || generationDispatch != nil || portalAppIDAdmission != nil
                    || providerAdmission != nil {
                    // A failed recheck must not be covered up by an older scope ledger entry.
                    return .failedBeforeSave(transactionError as? Failure ?? PrivateStoreFailure.make(
                        .persistenceFailure, operation: batch.operation, scope: batch.scope
                    ))
                }
                do {
                    let observedRevision = try Self.currentRevision(
                        for: scopedKey,
                        scopeBytes: scopeBytes,
                        generationsBytes: generationsBytes,
                        schema: schema,
                        in: context
                    )
                    if observedRevision > expectedRevision.value {
                        if let ledger = try Self.readCommitLedger(
                            scopeKey: scopedKey,
                            scopeBytes: scopeBytes,
                            generationsBytes: generationsBytes,
                            in: context
                        ),
                           ledger.batchID == commitIdentity.batchID,
                           ledger.operation == commitIdentity.operation,
                           ledger.expectedRevision == commitIdentity.expectedRevision,
                           ledger.resultingRevision == observedRevision,
                           ledger.mutationDigest == commitIdentity.mutationDigest {
                            if let generationDispatch {
                                let revision = try Self.storeMetadataRevision(
                                    schema: schema, installationID: installationID, in: context
                                )
                                let state = try ConfigurationGenerationAdmissionStorage.read(
                                    schema: schema, installation: installationID, storeRevision: revision, in: context
                                )
                                guard state.pending?.intent == generationDispatch.intent,
                                      state.pending?.ownerCommit?.matches(batch, ledger: ledger) == true else {
                                    return .saveFailed
                                }
                            }
                            return .reconciledAfterCommit
                        }
                        return .stale
                    }
                    if observedRevision == expectedRevision.value {
                        if !saveAttempted, let failure = transactionError as? Failure {
                            return .failedBeforeSave(failure)
                        }
                        return .failedBeforeSave(PrivateStoreFailure.make(
                            .persistenceFailure,
                            operation: batch.operation,
                            scope: batch.scope,
                            certainty: .unavailable,
                            phase: .committing
                        ))
                    }
                } catch { /* Keep the transaction's primary failure. */ }
                return saveAttempted ? .saveFailed : .failedBeforeSave(transactionError as? Failure ?? PrivateStoreFailure.make(
                        .persistenceFailure,
                        operation: batch.operation,
                        scope: batch.scope,
                        certainty: .unavailable,
                        phase: .committing
                    ))
            }
          }
        } onCancel: {
            portalCancellation.cancel()
        }

#if DEBUG
        if case .committed = outcome {
            portalAfterCommit?()
            afterSelectionSave?()
        }
#endif
        var postCommitFailure: Failure?
        if accountImportAdmission != nil, let authority = storeAuthority {
            do {
                try await refreshAccountImportAdmission(context: context, schema: schema, authority: authority)
            } catch {
                postCommitFailure = AccountRepositoryFailure.make(.unknownOutcome, operation: batch.operation, scope: batch.scope)
            }
        }
        switch outcome {
        case .committed, .reconciledAfterCommit:
            do {
                try applyFileProtectionIfPresent(phase: .afterCommit)
                let temporalMutations = try await context.perform {
                    try Self.currentTemporalMutations(
                        encodedMutations.mutations,
                        scopeBytes: scopeBytes,
                        generationsBytes: generationsBytes,
                        operationBytes: operationBytes,
                        in: context
                    )
                }
                await PrivateStoreProcessGate.shared.recordCurrentTemporalMutations(
                    storeIdentity: processStoreIdentity,
                    mutations: temporalMutations
                )
            } catch {
                readiness = .unavailable(PrivateStoreFailure.make(
                    .persistenceFailure,
                    operation: batch.operation,
                    scope: batch.scope,
                    certainty: .unknown,
                    phase: .committing
                ))
                postCommitFailure = PrivateStoreFailure.make(
                    .unknownOutcome,
                    operation: batch.operation,
                    scope: batch.scope,
                    certainty: .unknown,
                    phase: .committing
                )
                await PrivateStoreProcessGate.shared.invalidateCurrentTemporalMutations(
                    storeIdentity: processStoreIdentity,
                    mutations: encodedMutations.mutations
                )
            }
        case .unknownAfterCommit, .saveFailed:
            // A save may have changed the row even when the caller cannot establish its result.
            // Remove any prior freshness marker until a matching ledger retry revalidates it.
            await PrivateStoreProcessGate.shared.invalidateCurrentTemporalMutations(
                storeIdentity: processStoreIdentity,
                mutations: encodedMutations.mutations
            )
        default:
            break
        }
        await PrivateStoreProcessGate.shared.release()

        if let postCommitFailure {
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: nil,
                disposition: .unknown(postCommitFailure)
            )
        }

        switch outcome {
        case .committed, .reconciledAfterCommit:
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: nextRevision,
                disposition: .committed
            )
        case .unknownBeforeCommit:
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: nil,
                disposition: .unknown(PrivateStoreFailure.make(
                    .unknownOutcome,
                    operation: batch.operation,
                    scope: batch.scope,
                    certainty: .unknown,
                    phase: .committing
                ))
            )
        case .unknownAfterCommit:
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: nil,
                disposition: .unknown(PrivateStoreFailure.make(
                    .unknownOutcome,
                    operation: batch.operation,
                    scope: batch.scope,
                    certainty: .unknown,
                    phase: .committing
                ))
            )
        case .stale:
            throw PrivateStoreFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
        case .duplicateBatchIdentity:
            throw PrivateStoreFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
        case .cancelled:
            throw PrivateStoreFailure.make(.cancelled, operation: batch.operation, scope: batch.scope)
        case .saveFailed:
            return try CommitReceipt(
                batch: batch,
                expectedRevision: expectedRevision,
                resultingRevision: nil,
                disposition: .unknown(PrivateStoreFailure.make(
                    .unknownOutcome,
                    operation: batch.operation,
                    scope: batch.scope,
                    certainty: .unknown,
                    phase: .committing
                ))
            )
        case .failedBeforeSave(let failure):
            throw failure
        }
    }

    /// Owner-bound read path for current work. Process-relative values fail closed after restart.
    func read(
        owner: StoreOwner,
        key: StoreRecordKey,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> OwnerStoreRecord? {
        guard let result = try await readHistorical(
            owner: owner,
            key: key,
            scope: scope,
            generations: generations
        ) else { return nil }
        return try result.valueForCurrentWork()
    }

    /// Owner-bound historical read. The wrapper preserves the exact DTO and makes restart
    /// invalidation explicit; callers must use `valueForCurrentWork()` before authorizing work.
    func readHistorical(
        owner: StoreOwner,
        key: StoreRecordKey,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> PrivateOwnerRecordRead? {
        guard owner == key.owner,
              scope.installationID == installationID,
              case .ready = readiness,
              let schema = openedSchema,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.staleGeneration, scope: scope)
        }
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, scope: scope)
        }
        let keyFingerprint = try PrivatePersistenceKey.record(key)
        let revisionKey = try PrivatePersistenceKey.scope(scope, generations: generations)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let installationID = self.installationID
        let processStoreIdentity = self.processStoreIdentity
        // Serialize the persisted snapshot and freshness lookup with commits. Otherwise a read
        // could observe one row incarnation and a marker registered by a later replacement.
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let readSnapshot = try await context.perform { () throws -> PrivateOwnerReadSnapshot? in
                context.refreshAllObjects()
                if Task.isCancelled {
                    throw PrivateStoreFailure.make(.cancelled, scope: scope)
                }
                _ = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.fetchLimit = 2
                request.predicate = NSPredicate(format: "keyFingerprint == %@", keyFingerprint)
                let rows = try context.fetch(request)
                guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure, scope: scope) }
                guard let row = rows.first else { return nil }
                guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(owner),
                      let scopeData = row.value(forKey: "scopeData") as? Data,
                      let generationsData = row.value(forKey: "generationsData") as? Data else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                let storedScope: Scope
                let storedGenerations: ContextGenerations
                do {
                    storedScope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                    storedGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                    guard try PrivatePersistenceKey.encode(storedScope) == scopeData,
                          try PrivatePersistenceKey.encode(storedGenerations) == generationsData else {
                        throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                    }
                } catch {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                guard storedScope == scope, storedGenerations == generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: scope)
                }
                guard
                      let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                      let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                      let revisionText = row.value(forKey: "recordRevision") as? String,
                      let recordRevision = Self.parseRevision(revisionText),
                      recordRevision > 0,
                      let operationData = row.value(forKey: "operationData") as? Data,
                      let payload = row.value(forKey: "payload") as? Data else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                let committedRevision = try Self.currentRevision(
                    for: revisionKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                guard recordRevision <= committedRevision else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                let operation: OperationIdentity
                do {
                    operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                } catch {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                let record = try PrivateOwnerRecordCodec.decode(
                    typeCode: typeCode,
                    version: codecVersion,
                    payload: payload
                )
                try PrivateOwnerRecordCodec.validateRecordRevision(
                    record,
                    recordRevision: recordRevision,
                    scope: scope
                )
                guard record.owner == owner, record.key == key else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                try record.validate(
                    owner: owner,
                    operation: operation,
                    scope: scope,
                    generations: generations
                )
                let needsAccountProof = owner == .accounts || owner == .anisette || owner == .identities
                let quarantined = try needsAccountProof && scope.accountID.map {
                    try Self.legacyUnverifiedAccount($0, installation: installationID, in: context)
                } == true
                return PrivateOwnerReadSnapshot(
                    record: record,
                    quarantined: quarantined,
                    temporalIncarnation: PrivateTemporalRecordIncarnation(
                        keyFingerprint: keyFingerprint,
                        ownerCode: PrivatePersistenceKey.ownerCode(owner),
                        scopeData: scopeData,
                        generationsData: generationsData,
                        recordRevision: recordRevision,
                        recordTypeCode: typeCode,
                        codecVersion: codecVersion,
                        operationData: operationData,
                        payload: payload
                    )
                )
            }
            guard let readSnapshot else {
                await PrivateStoreProcessGate.shared.release()
                return nil
            }
            let freshness: PrivateOwnerRecordFreshness
            if readSnapshot.record.requiresOwnerRevalidationAfterRestart {
                freshness = await PrivateStoreProcessGate.shared.temporalValidity(
                    storeIdentity: processStoreIdentity,
                    incarnation: readSnapshot.temporalIncarnation
                )
            } else {
                freshness = .notProcessBound
            }
            await PrivateStoreProcessGate.shared.release()
            return PrivateOwnerRecordRead(
                historicalRecord: readSnapshot.record,
                freshness: freshness,
                recordRevision: readSnapshot.temporalIncarnation.recordRevision,
                quarantined: readSnapshot.quarantined
            )
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Reads the newest durable configuration snapshot for an exact scope and generation.
    /// Configuration snapshots are immutable rows keyed by their own configuration revision;
    /// the private-store scope revision is shared by other owner records and therefore cannot be
    /// used as a configuration pointer.  This bounded owner-specific scan keeps that distinction
    /// inside Infrastructure while preserving the existing serial read boundary.
    func readLatestConfiguration(
        scope settingScope: SettingScope,
        generations: ContextGenerations,
        schema: StoreSchema
    ) async throws -> ConfigSnapshot? {
        let scope = settingScope.identity
        guard scope.installationID == installationID,
              schema.version > 0,
              case .ready = readiness,
              openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        // Generations fence current work. ENT-25 keys saved preferences by exact scope and
        // configuration revision, so a session or pairing refresh cannot reset that history.
        _ = try StoreRevision(
            schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: 0
        )
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let result = try await context.perform { () throws -> ConfigSnapshot? in
                context.refreshAllObjects()
                return try Self.latestConfigurationInWriter(
                    settingScope, schema: schema, installationID: installationID,
                    scopeBytes: scopeBytes, context: context
                )
            }
            await PrivateStoreProcessGate.shared.release()
            return result
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    private static func latestConfigurationInWriter(
        _ settingScope: SettingScope,
        schema: StoreSchema,
        installationID: InstallationID,
        scopeBytes: Data,
        context: NSManagedObjectContext
    ) throws -> ConfigSnapshot? {
        let scope = settingScope.identity
        let storeRevision = try Self.storeMetadataRevision(
            schema: schema,
            installationID: installationID,
            in: context
        )
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = Self.maximumConfigurationRows + 1
        request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
        request.predicate = NSPredicate(
            format: "ownerCode == %d AND scopeData == %@ AND recordTypeCode == %d",
            PrivatePersistenceKey.ownerCode(.configuration),
            scopeBytes as NSData,
            Int(PrivateOwnerRecordCodec.configurationSnapshotTypeCode)
        )
        let rows = try context.fetch(request)
        guard rows.count <= Self.maximumConfigurationRows else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        var latest: ConfigSnapshot?
        var revisions = Set<UInt64>()
        var scopeRevisions: [Data: UInt64] = [:]
        for row in rows {
            guard let fingerprint = row.value(forKey: "keyFingerprint") as? String,
                  row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
                  let rowScope = row.value(forKey: "scopeData") as? Data,
                  let rowGenerations = row.value(forKey: "generationsData") as? Data,
                  rowScope == scopeBytes,
                  let revisionText = row.value(forKey: "recordRevision") as? String,
                  let recordRevision = Self.parseRevision(revisionText),
                  recordRevision > 0,
                  recordRevision <= storeRevision,
                  let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                  let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let payload = row.value(forKey: "payload") as? Data else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            let storedGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: rowGenerations)
            let scopeRevision: UInt64
            if let cached = scopeRevisions[rowGenerations] {
                scopeRevision = cached
            } else {
                let revisionKey = try PrivatePersistenceKey.scope(scope, generations: storedGenerations)
                scopeRevision = try Self.currentRevision(
                    for: revisionKey, scopeBytes: scopeBytes, generationsBytes: rowGenerations, schema: schema, in: context
                )
                scopeRevisions[rowGenerations] = scopeRevision
            }
            guard recordRevision <= scopeRevision else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
            let stored = try PrivateOwnerRecordCodec.configurationSnapshot(
                typeCode: typeCode, version: codecVersion, payload: payload
            )
            let scalarSnapshot = try stored.value
            let registry = scalarSnapshot.scope.kind == .global
                ? try Self.readProviderRegistryCompanion(
                    snapshotID: scalarSnapshot.id,
                    settingScope: scalarSnapshot.scope,
                    scope: scope,
                    generations: storedGenerations,
                    operation: operation,
                    recordRevision: recordRevision,
                    in: context
                )
                : nil
            let snapshot = try ConfigSnapshot(
                id: scalarSnapshot.id,
                scope: scalarSnapshot.scope,
                settings: scalarSnapshot.settings,
                compatibilityEntries: scalarSnapshot.compatibilityEntries,
                applicationLaunchState: scalarSnapshot.applicationLaunchState,
                providerRegistry: registry
            )
            let expectedKey = if stored.requestDigest != nil {
                try PrivatePersistenceKey.configurationSnapshot(id: snapshot.id, scope: snapshot.scope)
            } else {
                try PrivatePersistenceKey.record(.configuration(snapshot.id))
            }
            guard snapshot.scope.identity == scope, expectedKey == fingerprint else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
            try OwnerStoreRecord.configuration(snapshot).validate(
                owner: .configuration,
                operation: operation,
                scope: scope,
                generations: storedGenerations
            )
            guard snapshot.scope == settingScope else { continue }
            guard revisions.insert(snapshot.revision.rawValue).inserted else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            if latest == nil || snapshot.revision.rawValue > latest!.revision.rawValue {
                latest = snapshot
            }
        }
        return latest
    }

    /// Reads a configuration snapshot together with the exact owner attempt that committed it.
    /// The operation identity is persisted with every owner row, so this remains available after
    /// a process restart and does not rely on an in-memory repository or service acknowledgement.
    /// It is deliberately read-only: it never creates a revision or replays a mutation.
    func configurationCommit(
        snapshotID: ConfigSnapshotID,
        scope settingScope: SettingScope,
        generations: ContextGenerations,
        schema: StoreSchema
    ) async throws -> (snapshot: ConfigSnapshot, operation: OperationIdentity, requestDigest: String?)? {
        let scope = settingScope.identity
        guard scope.installationID == installationID,
              snapshotID.scope == scope,
              schema.version > 0,
              case .ready = readiness,
              openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        let fingerprint = try PrivatePersistenceKey.configurationSnapshot(id: snapshotID, scope: settingScope)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let matches = try await context.perform { () throws -> (
                snapshot: ConfigSnapshot, operation: OperationIdentity, requestDigest: String?
            )? in
                context.refreshAllObjects()
                let storeRevision = try Self.storeMetadataRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.fetchLimit = 2
                request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
                let rows = try context.fetch(request)
                guard rows.count <= 1 else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                guard let row = rows.first else { return nil }
                guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
                      row.value(forKey: "scopeData") as? Data == scopeBytes,
                      row.value(forKey: "generationsData") as? Data == generationsBytes,
                      let recordRevision = Self.parseRevision(row.value(forKey: "recordRevision")),
                      recordRevision > 0,
                      recordRevision <= storeRevision,
                      let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                      let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                      let operationData = row.value(forKey: "operationData") as? Data,
                      let payload = row.value(forKey: "payload") as? Data else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
                let storedOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                let stored = try PrivateOwnerRecordCodec.configurationSnapshot(typeCode: typeCode, version: codecVersion, payload: payload)
                let scalarSnapshot = try stored.value
                guard scalarSnapshot.id == snapshotID, scalarSnapshot.scope == settingScope else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: storedOperation, scope: scope)
                }
                let registry = scalarSnapshot.scope.kind == .global
                    ? try Self.readProviderRegistryCompanion(
                        snapshotID: scalarSnapshot.id,
                        settingScope: scalarSnapshot.scope,
                        scope: scope,
                        generations: generations,
                        operation: storedOperation,
                        recordRevision: recordRevision,
                        in: context
                    )
                    : nil
                let snapshot = try ConfigSnapshot(
                    id: scalarSnapshot.id,
                    scope: scalarSnapshot.scope,
                    settings: scalarSnapshot.settings,
                    compatibilityEntries: scalarSnapshot.compatibilityEntries,
                    applicationLaunchState: scalarSnapshot.applicationLaunchState,
                    providerRegistry: registry
                )
                try OwnerStoreRecord.configuration(snapshot).validate(
                    owner: .configuration,
                    operation: storedOperation,
                    scope: scope,
                    generations: generations
                )
                return (snapshot, storedOperation, stored.requestDigest)
            }
            await PrivateStoreProcessGate.shared.release()
            return matches
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Reads the durable retention receipt paired with one imported configuration snapshot.
    /// This is intentionally owner-bound and read-only: a retry may reconcile the original
    /// retained reference after restart, but it cannot manufacture a new retention authority.
    func configurationRetention(
        id: UUID,
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> ConfigurationRetainedReference? {
        guard let record = try await read(
            owner: .configuration,
            key: .configurationRetention(id),
            scope: scope,
            generations: generations
        ) else {
            return nil
        }
        guard case .configurationRetention(let reference) = record,
              reference.id == id,
              reference.scope == scope,
              reference.generations == generations else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        return reference
    }

    /// Reads Configuration-owned retained-reference metadata at one installation-wide store
    /// revision. The stateless keyset cursor remains usable after reopening the persistent store.
    /// This is not an M08 inventory and cannot establish artifact availability or authorize release.
    func configurationRetainedReferenceInventoryPage(
        scope: Scope,
        after cursor: ConfigurationRetainedReferenceInventoryCursor?,
        limit: Int,
        schema: StoreSchema
    ) async -> ConfigurationRetainedReferenceInventoryPage {
        guard Self.supportsRecoveryProtocol(schema.version),
              case .ready = readiness,
              openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext else {
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope, revision: nil, pageSize: limit, entries: [], end: .incomplete(.unavailable)
            )
        }
        guard scope.installationID == installationID,
              (1...ConfigurationRetainedReferenceInventoryPage.maximumPageSize).contains(limit) else {
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope, revision: nil, pageSize: limit, entries: [], end: .incomplete(.invalidRequest)
            )
        }
        guard !Task.isCancelled else {
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope, revision: nil, pageSize: limit, entries: [], end: .incomplete(.cancelled)
            )
        }

        let installationID = self.installationID
        let configurationOwnerCode = PrivatePersistenceKey.ownerCode(.configuration)
        await PrivateStoreProcessGate.shared.acquire()
        let page = await context.perform { () -> ConfigurationRetainedReferenceInventoryPage in
            context.refreshAllObjects()
            var observedRevision: StoreRevision?

            func incomplete(_ issue: ConfigurationRetainedReferenceInventoryIssue) -> ConfigurationRetainedReferenceInventoryPage {
                ConfigurationRetainedReferenceInventoryPage(
                    scope: scope,
                    revision: observedRevision,
                    pageSize: limit,
                    entries: [],
                    end: .incomplete(issue)
                )
            }

            do {
                guard let coordinator = context.persistentStoreCoordinator,
                      coordinator.persistentStores.count == 1,
                      let store = coordinator.persistentStores.first,
                      let uuid = coordinator.metadata(for: store)[NSStoreUUIDKey] as? String,
                      let storeUUID = UUID(uuidString: uuid) else {
                    return incomplete(.unavailable)
                }
                let beforeValue = try Self.storeMetadataRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                let installationScope = try Scope(installationID: installationID)
                let revision = try StoreRevision(
                    schemaID: schema.id,
                    schemaVersion: schema.version,
                    scope: installationScope,
                    generations: ContextGenerations(),
                    value: beforeValue
                )
                observedRevision = revision

                if let cursor {
                    guard cursor.scope == scope,
                          cursor.storeUUID == storeUUID,
                          cursor.revision.schemaID == schema.id,
                          cursor.revision.schemaVersion == schema.version,
                          cursor.revision.scope == installationScope,
                          cursor.revision.generations == ContextGenerations(),
                          cursor.revision.value == beforeValue,
                          cursor.pageSize == limit,
                          cursor.scannedRecordCount > 0,
                          cursor.retainedReferenceCount <= cursor.scannedRecordCount,
                          PrivatePersistenceKey.isFingerprint(cursor.afterKeyFingerprint) else {
                        return incomplete(.stale)
                    }
                }
                if Task.isCancelled { return incomplete(.cancelled) }

                let scopeBytes = try PrivatePersistenceKey.encode(scope)
                // Inspect type-19 rows across scopes so corrupt owner/scope metadata cannot be
                // hidden. Other unknown Configuration row types are relevant only in this exact
                // requested scope. Known configuration snapshots are not retention records.
                let retentionPredicate = NSPredicate(
                    format: "recordTypeCode == %d",
                    Int(PrivateOwnerRecordCodec.configurationRetentionTypeCode)
                )
                let unknownConfigurationPredicate = NSPredicate(
                    format: "ownerCode == %d AND scopeData == %@ AND recordTypeCode != %d AND recordTypeCode != %d",
                    Int(configurationOwnerCode),
                    scopeBytes as NSData,
                    Int(PrivateOwnerRecordCodec.configurationSnapshotTypeCode),
                    Int(PrivateOwnerRecordCodec.providerRegistryTypeCode)
                )
                let basePredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
                    retentionPredicate,
                    unknownConfigurationPredicate
                ])

                // Fetch one bounded ordered batch of identities. Materialize payloads one at a
                // time so corruption checks do not depend on loading an entire page of blobs.
                let scanBudget = Self.maximumConfigurationInventoryRowsPerPage
                let request = NSFetchRequest<NSManagedObjectID>(entityName: "OwnerRecord")
                request.resultType = .managedObjectIDResultType
                request.includesPropertyValues = false
                request.includesPendingChanges = false
                request.fetchLimit = scanBudget + 1
                request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
                if let key = cursor?.afterKeyFingerprint {
                    request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                        basePredicate,
                        NSPredicate(format: "keyFingerprint > %@", key)
                    ])
                } else {
                    request.predicate = basePredicate
                }

                let rowIDs = try context.fetch(request)
                var entries: [ConfigurationRetainedReferenceInventoryEntry] = []
                entries.reserveCapacity(limit)
                var lastKey = cursor?.afterKeyFingerprint
                var scannedThisPage = 0
                var scannedTotal = cursor?.scannedRecordCount ?? 0
                var retainedTotal = cursor?.retainedReferenceCount ?? 0

                for rowID in rowIDs.prefix(scanBudget) {
                    if entries.count == limit { break }
                    if Task.isCancelled { return incomplete(.cancelled) }
                    let row = try context.existingObject(with: rowID)

                    // At most one persisted metadata payload is materialized at a time. Writes
                    // are bounded to maximumEncodedRecordBytes; a corrupt oversized row is
                    // rejected immediately after its single-row read.
                    let key = row.value(forKey: "keyFingerprint") as? String
                    let storedOwner = row.value(forKey: "ownerCode") as? Int16
                    let scopeData = row.value(forKey: "scopeData") as? Data
                    let generationsData = row.value(forKey: "generationsData") as? Data
                    let revisionText = row.value(forKey: "recordRevision") as? String
                    let typeCode = row.value(forKey: "recordTypeCode") as? Int16
                    let codecVersion = row.value(forKey: "codecVersion") as? Int64
                    let operationData = row.value(forKey: "operationData") as? Data
                    let payload = row.value(forKey: "payload") as? Data
                    context.refresh(row, mergeChanges: false)

                    guard let key,
                          PrivatePersistenceKey.isFingerprint(key),
                          lastKey.map({ key > $0 }) ?? true,
                          let storedOwner,
                          let scopeData,
                          scopeData.count <= 65_536,
                          let generationsData,
                          generationsData.count <= 65_536,
                          let revisionText,
                          revisionText.utf8.count <= 20,
                          let recordRevision = Self.parseRevision(revisionText),
                          recordRevision > 0,
                          recordRevision <= beforeValue,
                          let typeCode,
                          let codecVersion,
                          let operationData,
                          operationData.count <= 65_536,
                          let payload,
                          payload.count <= Self.maximumEncodedRecordBytes else {
                        return incomplete(.corrupt)
                    }
                    guard typeCode == PrivateOwnerRecordCodec.configurationRetentionTypeCode else {
                        return incomplete(.unknown)
                    }
                    guard storedOwner == configurationOwnerCode else {
                        return incomplete(.corrupt)
                    }
                    guard codecVersion == Self.codecVersion else {
                        return incomplete(.unsupported)
                    }

                    let storedScope: Scope
                    let generations: ContextGenerations
                    let operation: OperationIdentity
                    do {
                        storedScope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                        generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                        operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                    } catch {
                        return incomplete(.corrupt)
                    }
                    guard storedScope.installationID == installationID,
                          try PrivatePersistenceKey.encode(storedScope) == scopeData,
                          try PrivatePersistenceKey.encode(generations) == generationsData,
                          try PrivatePersistenceKey.encode(operation) == operationData else {
                        return incomplete(.corrupt)
                    }

                    let record: OwnerStoreRecord
                    do {
                        record = try PrivateOwnerRecordCodec.decode(
                            typeCode: typeCode,
                            version: codecVersion,
                            payload: payload
                        )
                    } catch {
                        return incomplete(.corrupt)
                    }
                    guard record.owner == .configuration,
                          case .configurationRetention(let reference) = record,
                          reference.scope == storedScope,
                          reference.generations == generations,
                          reference.operation == operation,
                          reference.id == operation.attemptID.rawValue,
                          try PrivatePersistenceKey.record(.configurationRetention(reference.id)) == key else {
                        return incomplete(.corrupt)
                    }
                    do {
                        try record.validate(
                            owner: .configuration,
                            operation: operation,
                            scope: storedScope,
                            generations: generations
                        )
                    } catch {
                        return incomplete(.corrupt)
                    }

                    lastKey = key
                    scannedThisPage += 1
                    let (nextScanned, scanOverflow) = scannedTotal.addingReportingOverflow(1)
                    guard !scanOverflow else { return incomplete(.unknown) }
                    scannedTotal = nextScanned
                    if storedScope == scope {
                        let (nextRetained, retainedOverflow) = retainedTotal.addingReportingOverflow(1)
                        guard !retainedOverflow else { return incomplete(.unknown) }
                        retainedTotal = nextRetained
                        entries.append(ConfigurationRetainedReferenceInventoryEntry(
                            reference: reference,
                            recordOperation: operation,
                            recordRevision: recordRevision
                        ))
                    }
                }

                if Task.isCancelled { return incomplete(.cancelled) }
                let afterValue = try Self.storeMetadataRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                guard afterValue == beforeValue else { return incomplete(.stale) }

                if scannedThisPage == rowIDs.count {
                    return ConfigurationRetainedReferenceInventoryPage(
                        scope: scope,
                        revision: revision,
                        pageSize: limit,
                        entries: entries,
                        end: .complete(ConfigurationRetainedReferenceInventoryCoverage(
                            scope: scope,
                            revision: revision,
                            scannedRecordCount: scannedTotal,
                            retainedReferenceCount: retainedTotal
                        ))
                    )
                }
                guard let lastKey else { return incomplete(.unknown) }
                let nextCursor = ConfigurationRetainedReferenceInventoryCursor(
                    scope: scope,
                    revision: revision,
                    pageSize: limit,
                    scannedRecordCount: scannedTotal,
                    retainedReferenceCount: retainedTotal,
                    storeUUID: storeUUID,
                    afterKeyFingerprint: lastKey
                )
                return ConfigurationRetainedReferenceInventoryPage(
                    scope: scope,
                    revision: revision,
                    pageSize: limit,
                    entries: entries,
                    end: .next(nextCursor)
                )
            } catch let failure as Failure {
                switch failure.code {
                case .cancelled: return incomplete(.cancelled)
                case .staleGeneration: return incomplete(.stale)
                case .integrityFailure: return incomplete(.corrupt)
                case .invalidInput: return incomplete(.invalidRequest)
                case .unavailable, .persistenceFailure: return incomplete(.unavailable)
                default: return incomplete(.unknown)
                }
            } catch {
                return incomplete(.unknown)
            }
        }
        await PrivateStoreProcessGate.shared.release()
        if Task.isCancelled {
            return ConfigurationRetainedReferenceInventoryPage(
                scope: scope, revision: nil, pageSize: limit, entries: [], end: .incomplete(.cancelled)
            )
        }
        return page
    }

    /// Returns the current owner-bound revision; it is confined to Infrastructure.
    func revision(
        for scope: Scope,
        generations: ContextGenerations
    ) async throws -> StoreRevision {
        guard scope.installationID == installationID,
              case .ready = readiness,
              let schema = openedSchema,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        let key = try PrivatePersistenceKey.scope(scope, generations: generations)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let installationID = self.installationID
        let value = try await context.perform {
            context.refreshAllObjects()
            _ = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
            return try Self.currentRevision(
                for: key,
                scopeBytes: scopeBytes,
                generationsBytes: generationsBytes,
                schema: schema,
                in: context
            )
        }
        return try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope,
            generations: generations,
            value: value
        )
    }

    /// Reads the complete identity-owner partition and its scope revision under the same process
    /// gate. Unsupported or corrupt rows make the returned inventory incomplete; they are never
    /// silently treated as absent identities.
    func identityInventorySnapshot(
        scope: Scope,
        generations: ContextGenerations
    ) async throws -> PrivateIdentityInventorySnapshot {
        guard scope.installationID == installationID,
              case .ready = readiness,
              let schema = openedSchema,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        _ = try IdentityInventoryRequest(scope: scope, generations: generations)
        if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: scope) }
        let scopeKey = try PrivatePersistenceKey.scope(scope, generations: generations)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let snapshot = try await context.perform { () throws -> PrivateIdentityInventorySnapshot in
                context.refreshAllObjects()
                if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: scope) }
                _ = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                let scopeRevision = try Self.currentRevision(
                    for: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                let revision = try StoreRevision(
                    schemaID: schema.id,
                    schemaVersion: schema.version,
                    scope: scope,
                    generations: generations,
                    value: scopeRevision
                )
                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.predicate = NSPredicate(
                    format: "ownerCode == %d",
                    PrivatePersistenceKey.ownerCode(.identities)
                )
                request.fetchLimit = Self.maximumConfigurationRows + 1
                request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
                let rows = try context.fetch(request)
                guard rows.count <= Self.maximumConfigurationRows else {
                    return PrivateIdentityInventorySnapshot(revision: revision, entries: [], issue: .partial)
                }

                var entries: [PrivateIdentityInventoryEntry] = []
                var issue: IdentityInventoryIssue?
                func recordIssue(_ candidate: IdentityInventoryIssue) {
                    let priority: [IdentityInventoryIssue: Int] = [
                        .partial: 0, .unavailable: 1, .stale: 2, .unsupported: 3,
                        .corrupt: 4, .conflicting: 5, .accessDenied: 6
                    ]
                    if let current = issue {
                        if priority[candidate, default: 0] > priority[current, default: 0] { issue = candidate }
                    } else {
                        issue = candidate
                    }
                }

                for row in rows {
                    guard let rowScopeData = row.value(forKey: "scopeData") as? Data,
                          let rowGenerationsData = row.value(forKey: "generationsData") as? Data else {
                        recordIssue(.corrupt)
                        continue
                    }
                    let rowScope: Scope
                    let rowGenerations: ContextGenerations
                    do {
                        rowScope = try PrivatePersistenceKey.decode(Scope.self, from: rowScopeData)
                        rowGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: rowGenerationsData)
                        guard try PrivatePersistenceKey.encode(rowScope) == rowScopeData,
                              try PrivatePersistenceKey.encode(rowGenerations) == rowGenerationsData else {
                            recordIssue(.corrupt)
                            continue
                        }
                    } catch {
                        recordIssue(.corrupt)
                        continue
                    }
                    guard rowScope == scope else { continue }
                    guard rowGenerations == generations else {
                        recordIssue(.stale)
                        continue
                    }
                    guard let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                          let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                          let revisionText = row.value(forKey: "recordRevision") as? String,
                          let rowRevision = UInt64(revisionText), rowRevision > 0,
                          rowRevision <= scopeRevision,
                          let keyFingerprint = row.value(forKey: "keyFingerprint") as? String,
                          let operationData = row.value(forKey: "operationData") as? Data,
                          let payload = row.value(forKey: "payload") as? Data,
                          payload.count <= Self.maximumEncodedRecordBytes else {
                        recordIssue(.corrupt)
                        continue
                    }
                    guard typeCode == PrivateOwnerRecordCodec.identityRecordTypeCode
                            || typeCode == PrivateOwnerRecordCodec.identityKeyBindingTypeCode
                            || (schema.version >= Self.identityLifecycleWriterSchemaVersion
                                && typeCode == PrivateOwnerRecordCodec.identityLifecycleTypeCode) else {
                        recordIssue(.unsupported)
                        continue
                    }
                    do {
                        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                        guard try PrivatePersistenceKey.encode(operation) == operationData else {
                            recordIssue(.corrupt)
                            continue
                        }
                        let record = try PrivateOwnerRecordCodec.decode(
                            typeCode: typeCode, version: codecVersion, payload: payload
                        )
                        try PrivateOwnerRecordCodec.validateRecordRevision(
                            record, recordRevision: rowRevision, scope: rowScope
                        )
                        try record.validate(
                            owner: .identities,
                            operation: operation,
                            scope: rowScope,
                            generations: rowGenerations
                        )
                        guard keyFingerprint == (try PrivatePersistenceKey.record(record.key)) else {
                            recordIssue(.corrupt)
                            continue
                        }
                        switch record {
                        case .identity(let report):
                            recordIssue(.unsupported)
                            entries.append(PrivateIdentityInventoryEntry(
                                report: report, keyReference: nil, recordRevision: rowRevision
                            ))
                        case .identityKeyBinding(let binding):
                            entries.append(PrivateIdentityInventoryEntry(
                                report: binding.identity, keyReference: binding.keyReference,
                                recordRevision: rowRevision
                            ))
                        case .identityLifecycle:
                            // Lifecycle rows are owner evidence, not identity-list entries.
                            continue
                        default:
                            recordIssue(.corrupt)
                        }
                    } catch let failure as Failure {
                        recordIssue(failure.code == .unavailable ? .unsupported : .corrupt)
                    } catch {
                        recordIssue(.corrupt)
                    }
                }
                entries.sort { $0.report.identityID.rawValue.uuidString < $1.report.identityID.rawValue.uuidString }
                return PrivateIdentityInventorySnapshot(revision: revision, entries: entries, issue: issue)
            }
            await PrivateStoreProcessGate.shared.release()
            return snapshot
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Reads exact M06 key bindings for recovery from one installation revision. The scope is
    /// exact, but generation partitions are all included: old generations remain protected and
    /// must be represented or make the inventory incomplete. Legacy, unsupported, or corrupt
    /// rows are retained as typed incomplete coverage; they never become an empty inventory.
    func identityRecoveryInventorySnapshot(
        scope: Scope,
        expectedRevision: StoreRevision,
        schema: StoreSchema
    ) async throws -> PrivateIdentityRecoveryInventorySnapshot {
        let installationScope = try Scope(installationID: installationID)
        guard Self.supportsRecoveryProtocol(schema.version),
              expectedRevision.schemaID == schema.id,
              expectedRevision.schemaVersion == schema.version,
              expectedRevision.scope == installationScope,
              expectedRevision.generations == ContextGenerations(),
              expectedRevision.value > 0,
              scope.installationID == installationID,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              case .ready = readiness,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.staleGeneration, scope: scope)
        }
        guard !Task.isCancelled else { throw PrivateStoreFailure.make(.cancelled, scope: scope) }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let snapshot = try await context.perform { () throws -> PrivateIdentityRecoveryInventorySnapshot in
                context.refreshAllObjects()
                guard !Task.isCancelled else { throw PrivateStoreFailure.make(.cancelled, scope: scope) }
                let storeRevision = try Self.storeMetadataRevision(
                    schema: schema, installationID: installationID, in: context
                )
                guard storeRevision == expectedRevision.value else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: scope)
                }

                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.predicate = NSPredicate(
                    format: "ownerCode == %d",
                    PrivatePersistenceKey.ownerCode(.identities)
                )
                request.fetchLimit = Self.maximumConfigurationRows + 1
                request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
                let rows = try context.fetch(request)
                guard rows.count <= Self.maximumConfigurationRows else {
                    return PrivateIdentityRecoveryInventorySnapshot(
                        revision: expectedRevision, entries: [], lifecycleEntries: [], issue: .partial
                    )
                }

                var entries: [PrivateIdentityRecoveryInventoryEntry] = []
                var lifecycleEntries: [PrivateIdentityRecoveryLifecycleEntry] = []
                var issue: IdentityInventoryIssue?
                var scopeRevisions: [ContextGenerations: StoreRevision] = [:]
                func recordIssue(_ candidate: IdentityInventoryIssue) {
                    let priority: [IdentityInventoryIssue: Int] = [
                        .partial: 0, .unavailable: 1, .stale: 2, .unsupported: 3,
                        .corrupt: 4, .conflicting: 5, .accessDenied: 6
                    ]
                    if let current = issue {
                        if priority[candidate, default: 0] > priority[current, default: 0] { issue = candidate }
                    } else {
                        issue = candidate
                    }
                }

                for row in rows {
                    guard let scopeData = row.value(forKey: "scopeData") as? Data,
                          let generationsData = row.value(forKey: "generationsData") as? Data else {
                        recordIssue(.corrupt)
                        continue
                    }
                    let rowScope: Scope
                    let rowGenerations: ContextGenerations
                    do {
                        rowScope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                        rowGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                        guard try PrivatePersistenceKey.encode(rowScope) == scopeData,
                              try PrivatePersistenceKey.encode(rowGenerations) == generationsData else {
                            recordIssue(.corrupt)
                            continue
                        }
                    } catch {
                        recordIssue(.corrupt)
                        continue
                    }
                    guard rowScope == scope else { continue }
                    guard let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                          let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                          let rowRevisionText = row.value(forKey: "recordRevision") as? String,
                          let rowRevision = UInt64(rowRevisionText), rowRevision > 0,
                          let fingerprint = row.value(forKey: "keyFingerprint") as? String,
                          let operationData = row.value(forKey: "operationData") as? Data,
                          let payload = row.value(forKey: "payload") as? Data,
                          payload.count <= Self.maximumEncodedRecordBytes else {
                        recordIssue(.corrupt)
                        continue
                    }

                    let ownerRevision: StoreRevision
                    if let cached = scopeRevisions[rowGenerations] {
                        ownerRevision = cached
                    } else {
                        do {
                            let generationsBytes = try PrivatePersistenceKey.encode(rowGenerations)
                            let revisionValue = try Self.currentRevision(
                                for: PrivatePersistenceKey.scope(rowScope, generations: rowGenerations),
                                scopeBytes: scopeData,
                                generationsBytes: generationsBytes,
                                schema: schema,
                                in: context
                            )
                            let current = try StoreRevision(
                                schemaID: schema.id,
                                schemaVersion: schema.version,
                                scope: rowScope,
                                generations: rowGenerations,
                                value: revisionValue
                            )
                            scopeRevisions[rowGenerations] = current
                            ownerRevision = current
                        } catch {
                            recordIssue(.corrupt)
                            continue
                        }
                    }
                    guard rowRevision <= ownerRevision.value else {
                        recordIssue(.corrupt)
                        continue
                    }
                    guard typeCode == PrivateOwnerRecordCodec.identityRecordTypeCode
                            || typeCode == PrivateOwnerRecordCodec.identityKeyBindingTypeCode
                            || (schema.version >= Self.identityLifecycleWriterSchemaVersion
                                && typeCode == PrivateOwnerRecordCodec.identityLifecycleTypeCode) else {
                        recordIssue(.unsupported)
                        continue
                    }
                    do {
                        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                        guard try PrivatePersistenceKey.encode(operation) == operationData else {
                            recordIssue(.corrupt)
                            continue
                        }
                        let record = try PrivateOwnerRecordCodec.decode(
                            typeCode: typeCode, version: codecVersion, payload: payload
                        )
                        try PrivateOwnerRecordCodec.validateRecordRevision(
                            record, recordRevision: rowRevision, scope: rowScope
                        )
                        try record.validate(
                            owner: .identities,
                            operation: operation,
                            scope: rowScope,
                            generations: rowGenerations
                        )
                        guard fingerprint == (try PrivatePersistenceKey.record(record.key)) else {
                            recordIssue(.corrupt)
                            continue
                        }
                        switch record {
                        case .identity(let report):
                            recordIssue(.unsupported)
                            entries.append(PrivateIdentityRecoveryInventoryEntry(
                                report: report, keyReference: nil, certificateMaterialReference: nil,
                                ownerRevision: ownerRevision,
                                keyFingerprint: fingerprint
                            ))
                        case .identityKeyBinding(let binding):
                            entries.append(PrivateIdentityRecoveryInventoryEntry(
                                report: binding.identity,
                                keyReference: binding.keyReference,
                                certificateMaterialReference: binding.certificateMaterialReference,
                                ownerRevision: ownerRevision,
                                keyFingerprint: fingerprint
                            ))
                        case .identityLifecycle(let lifecycle):
                            lifecycleEntries.append(PrivateIdentityRecoveryLifecycleEntry(
                                record: lifecycle,
                                recordRevision: rowRevision,
                                ownerRevision: ownerRevision,
                                keyFingerprint: fingerprint
                            ))
                        default:
                            recordIssue(.corrupt)
                        }
                    } catch let failure as Failure {
                        recordIssue(failure.code == .unavailable ? .unsupported : .corrupt)
                    } catch {
                        recordIssue(.corrupt)
                    }
                }
                // `rows` came from the unique persisted key-fingerprint sort, so preserving
                // append order gives recovery pages deterministic ordering across generations.
                return PrivateIdentityRecoveryInventorySnapshot(
                    revision: expectedRevision,
                    entries: entries,
                    lifecycleEntries: lifecycleEntries,
                    issue: issue
                )
            }
            await PrivateStoreProcessGate.shared.release()
            return snapshot
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    var testStoreURL: URL? { storeURL }

    func simulateProcessRestartForTesting() async {
        await PrivateStoreProcessGate.shared.simulateProcessRestartForTesting(
            storeIdentity: processStoreIdentity
        )
    }

    func setStoreMetadataRevisionForTesting(_ rawValue: String) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            request.fetchLimit = 2
            request.predicate = NSPredicate(format: "key == %@", "schema")
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            row.setValue(rawValue, forKey: "revisionValue")
            try context.save()
        }
    }

    func removeStoreMetadataRowForTesting() async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            request.fetchLimit = 2
            request.predicate = NSPredicate(format: "key == %@", "schema")
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            context.delete(row)
            try context.save()
        }
    }

    func corruptRecordPayload(for key: StoreRecordKey, with data: Data) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            row.setValue(data, forKey: "payload")
            try context.save()
        }
    }

    func corruptRecordOperationData(for key: StoreRecordKey, with data: Data) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            row.setValue(data, forKey: "operationData")
            try context.save()
        }
    }

    func corruptRecordOwnerCodeForTesting(_ key: StoreRecordKey, to owner: StoreOwner) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            row.setValue(PrivatePersistenceKey.ownerCode(owner), forKey: "ownerCode")
            try context.save()
        }
    }

    func setRecordCodecVersion(for key: StoreRecordKey, to version: Int64) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            row.setValue(version, forKey: "codecVersion")
            try context.save()
        }
    }

    func setRecordTypeCodeForTesting(for key: StoreRecordKey, to typeCode: Int16) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            row.setValue(typeCode, forKey: "recordTypeCode")
            try context.save()
        }
    }

    func addUnknownRecordPayloadField(for key: StoreRecordKey, name: String) async throws {
        guard let context = writerContext else { throw PrivateStoreFailure.make(.unavailable) }
        let fingerprint = try PrivatePersistenceKey.record(key)
        try await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 1
            request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
            guard let row = try context.fetch(request).first,
                  let existing = row.value(forKey: "payload") as? Data,
                  let envelope = try? PrivatePersistenceKey.decode(PrivateOwnerRecordEnvelope.self, from: existing),
                  var object = try JSONSerialization.jsonObject(with: envelope.payload) as? [String: Any] else {
                throw PrivateStoreFailure.make(.unavailable)
            }
            object[name] = "unexpected"
            let alteredEnvelope = PrivateOwnerRecordEnvelope(
                formatIdentifier: envelope.formatIdentifier,
                formatVersion: envelope.formatVersion,
                recordTypeCode: envelope.recordTypeCode,
                payload: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            )
            row.setValue(try PrivatePersistenceKey.encode(alteredEnvelope), forKey: "payload")
            try context.save()
        }
    }

    private var storeURL: URL? {
        (injectedRootURL ?? Self.applicationSupportURL(fileManager: fileManager))?
            .appendingPathComponent(StoreMigrator.storeFileName, isDirectory: false)
    }

    private var processStoreIdentity: String {
        let material = storeURL?.standardizedFileURL.path ?? installationID.rawValue.uuidString
        return SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func openStore(_ schema: StoreSchema) async -> StoreReadiness {
        guard schema.version <= Self.configurationWriterSchemaVersion else {
            return .unsupportedSchema(actualVersion: schema.version)
        }
        guard writerAuthorized else {
            return .unavailable(PrivateStoreFailure.make(.userRejected, phase: .acquiring))
        }
        if let openBarrier { await openBarrier.pauseIfRequested() }
        if armedFault == .lockedOnOpen {
            armedFault = .none
            return .locked(PrivateStoreFailure.make(.unavailable, certainty: .unavailable))
        }
        if armedFault == .temporarilyUnavailableOnOpen {
            armedFault = .none
            return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
        }
        guard let rootURL = injectedRootURL ?? Self.applicationSupportURL(fileManager: fileManager),
              let storeURL else {
            return .unavailable(PrivateStoreFailure.make(.unavailable))
        }

        do {
            try fileManager.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true,
                attributes: Self.directoryAttributes
            )
            try setDirectoryProtection(at: rootURL)
        } catch let failure as Failure {
            return .unavailable(failure)
        } catch {
            return Self.readiness(for: error, existingStore: false)
        }

        let migrationAuthority: StoreMigrationAuthority
        if let startupAuthority {
            self.startupAuthority = nil
            guard startupAuthority.isHeld, startupAuthority.rootURL == rootURL.standardizedFileURL else {
                return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
            }
            migrationAuthority = startupAuthority
        } else {
            do {
                migrationAuthority = try requiresApplicationOwnerAdmission
                    ? StoreMigrator.acquireApplicationAuthority(in: rootURL)
                    : StoreMigrator.acquireExclusiveAuthority(in: rootURL)
            } catch {
                return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
            }
        }
        let coordinators = StoreMigrationCoordinatorRegistry.shared
        var coordinatorAdmitted = false
        var authorityTransferred = false
        defer {
            if !authorityTransferred {
                if coordinatorAdmitted { coordinators.unregisterOpenCoordinator(for: storeURL) }
                migrationAuthority.close()
            }
        }

        let mainExists = fileManager.fileExists(atPath: storeURL.path)
        let sidecarExists = ["-wal", "-shm"].contains {
            fileManager.fileExists(atPath: storeURL.path + $0)
        }
        if !mainExists && sidecarExists {
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        }
        guard mainExists || !applicationStoreMustExist else {
            return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
        }
        if requiresApplicationOwnerAdmission && mainExists { applicationStoreMustExist = true }
        if mainExists {
            do {
                // A prior startup may have created the SQLite file and then failed while
                // applying its protection policy. Re-establish file privacy before migration
                // metadata inspection, which deliberately rejects permissive store files.
                try applyFileProtectionIfPresent(phase: .reopen)
            } catch {
                return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
            }
        }
        let managedObjectModel = Self.makeModel()
        let supportedWriter = Self.supportsRecoveryProtocol(schema.version)
            || StoreMigrator.routeExists(from: schema.version, to: schema.version)
        do {
            if mainExists {
                // A V3 writer must refuse a V4 marker before invoking its migration path. Checking
                // the exact persisted marker first keeps a newer store explicitly unsupported; it
                // must not be mislabeled as corrupt by an upgrader that cannot understand V4 rows.
                if case .versionMismatch(let actualVersion) = try StoreMigrator.inspect(
                    storeURL: storeURL,
                    schema: schema,
                    installationID: installationID,
                    model: managedObjectModel
                ), actualVersion > schema.version {
                    return .unsupportedSchema(actualVersion: actualVersion)
                }
            }
            if Self.supportsRecoveryProtocol(schema.version) {
                let migrationsURL = rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
                switch try StoreMigrator.upgradeWriterProtocol(
                    storeURL: storeURL,
                    migrationDirectoryURL: migrationsURL,
                    schema: schema,
                    installationID: installationID,
                    model: managedObjectModel,
                    authority: migrationAuthority,
                    faults: migrationFaults
                ) {
                case .notRequired, .completed:
                    break
                case .pending(let sourceVersion):
                    return .migrationRequired(actualVersion: sourceVersion)
                }
            }
            if supportedWriter {
                let migrationsURL = rootURL.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true)
                switch try StoreMigrator.recoverInterruptedAttempt(
                    storeURL: storeURL,
                    migrationDirectoryURL: migrationsURL,
                    schema: schema,
                    installationID: installationID,
                    model: managedObjectModel,
                    authority: migrationAuthority
                ) {
                case .noAttempt, .recoveredNoOp, .alreadyCompleted:
                    break
                case .recoveryRequired(_, let sourceVersion):
                    return .migrationRequired(actualVersion: sourceVersion)
                }
            }
            try coordinators.admitOpenCoordinator(for: storeURL)
            coordinatorAdmitted = true
            switch try StoreMigrator.inspect(
                storeURL: storeURL,
                schema: schema,
                installationID: installationID,
                model: managedObjectModel
            ) {
            case .uninitialized, .compatible:
                guard supportedWriter else {
                    return .unsupportedSchema(actualVersion: schema.version)
                }
            case .versionMismatch(let actualVersion) where actualVersion == StoreMigrator.currentSchemaVersion
                    && actualVersion < schema.version
                    && schema.canRead(version: actualVersion):
                return .migrationRequired(actualVersion: actualVersion)
            case .versionMismatch(let actualVersion):
                return .unsupportedSchema(actualVersion: actualVersion)
            case .incompatible:
                return .unsupportedSchema(actualVersion: schema.version)
            }
        } catch StoreMigrationError.corruptStore {
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        } catch StoreMigrationError.activeStoreCoordinator {
            return .migrationRequired(actualVersion: StoreMigrator.currentSchemaVersion)
        } catch StoreMigrationError.lockUnavailable {
            return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
        } catch StoreMigrationError.injectedFailure {
            return .migrationRequired(actualVersion: StoreMigrator.currentSchemaVersion)
        } catch {
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        }

        let persistentContainer = NSPersistentContainer(
            name: StoreMigrator.currentModelIdentifier,
            managedObjectModel: managedObjectModel
        )
        var openedContext: NSManagedObjectContext?
        var coordinatorTransferred = false
        defer {
            if !coordinatorTransferred,
               !Self.closePersistentContainer(persistentContainer, writerContext: openedContext) {
                // Failed startup may retain its coordinator. Keep the lock with it so no
                // other process can migrate beneath an attached Core Data store.
                container = persistentContainer
                writerContext = openedContext
                storeAuthority = migrationAuthority
                activeStoreURL = storeURL
                authorityTransferred = true
            }
        }
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        description.shouldMigrateStoreAutomatically = false
        description.shouldInferMappingModelAutomatically = false
        var pragmas = ["journal_mode": "WAL", "secure_delete": "YES"]
        if Self.supportsRecoveryProtocol(schema.version) { pragmas["synchronous"] = "FULL" }
        description.setOption(pragmas as NSDictionary, forKey: NSSQLitePragmasOption)
        #if os(iOS)
        description.setOption(
            FileProtectionType.completeUntilFirstUserAuthentication as NSObject,
            forKey: NSPersistentStoreFileProtectionKey
        )
        #endif
        persistentContainer.persistentStoreDescriptions = [description]

        let loadFailure = await withCheckedContinuation { continuation in
            persistentContainer.loadPersistentStores { _, error in
                continuation.resume(returning: error)
            }
        }
        if let loadFailure {
            return Self.readiness(for: loadFailure, existingStore: mainExists)
        }

        let context = persistentContainer.newBackgroundContext()
        openedContext = context
        context.mergePolicy = NSMergePolicy(merge: .errorMergePolicyType)
        context.undoManager = nil
        let installationID = self.installationID
        let metadataRevisionOverride: String??
        if case .metadataRevisionOverride(let override) = armedFault {
            metadataRevisionOverride = .some(override)
            armedFault = .none
        } else {
            metadataRevisionOverride = nil
        }
        let status: PrivateStoreMetadataStatus
        do {
            status = try await context.perform {
                let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
                request.fetchLimit = 2
                let rows = try context.fetch(request)
                guard rows.count <= 1 else { return .corrupt }
                if let row = rows.first {
                    guard let storedSchemaID = row.value(forKey: "schemaID") as? String,
                          let storedVersion = row.value(forKey: "schemaVersion") as? Int64,
                          let storedInstallationID = row.value(forKey: "installationID") as? String,
                          storedInstallationID == installationID.rawValue.uuidString,
                          storedVersion > 0,
                          storedVersion <= Int64(UInt32.max) else {
                        return .corrupt
                    }
                    if storedSchemaID != schema.id.rawValue.uuidString {
                        return .unsupported(UInt32(clamping: storedVersion))
                    }
                    if storedVersion > Int64(schema.version) {
                        return .unsupported(UInt32(clamping: storedVersion))
                    }
                    if storedVersion < Int64(schema.version) {
                        return .migrationRequired(UInt32(clamping: storedVersion))
                    }
                    guard let revision = Self.parseRevision(row.value(forKey: "revisionValue")) else {
                        return .corrupt
                    }
                    if let override = metadataRevisionOverride {
                        guard let override, let value = Self.parseRevision(override) else { return .corrupt }
                        return .compatible(value)
                    }
                    return .compatible(revision)
                }
                guard !mainExists else { return .corrupt }
                let row = NSManagedObject(
                    entity: try Self.entity(named: "StoreMetadata", in: context),
                    insertInto: context
                )
                row.setValue("schema", forKey: "key")
                row.setValue(schema.id.rawValue.uuidString, forKey: "schemaID")
                row.setValue(Int64(schema.version), forKey: "schemaVersion")
                row.setValue(installationID.rawValue.uuidString, forKey: "installationID")
                row.setValue("0", forKey: "revisionValue")
                if schema.version >= Self.generationAdmissionWriterSchemaVersion {
                    try ConfigurationGenerationAdmissionStorage.write(
                        ConfigurationGenerationAdmissionState(schema: schema, installationID: installationID, storeRevision: 0),
                        in: context
                    )
                }
                try context.save()
                return .initialized
            }
        } catch {
            context.rollback()
            return Self.readiness(for: error, existingStore: mainExists)
        }

        switch status {
        case .corrupt:
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        case .unsupported(let actual):
            return .unsupportedSchema(actualVersion: actual)
        case .migrationRequired(let actual):
            return .migrationRequired(actualVersion: actual)
        case .compatible, .initialized:
            if requiresApplicationOwnerAdmission { applicationStoreMustExist = true }
            if !mainExists {
                do {
                    try applyFileProtectionIfPresent(phase: .duringOpen)
                } catch {
                    return .unavailable(PrivateStoreFailure.make(.unavailable, phase: .acquiring))
                }
            }
            do {
                let scope = try Scope(installationID: installationID)
                let revisionValue: UInt64
                if case .compatible(let value) = status { revisionValue = value }
                else { revisionValue = 0 }
                let revision = try StoreRevision(
                    schemaID: schema.id,
                    schemaVersion: schema.version,
                    scope: scope,
                    generations: ContextGenerations(),
                    value: revisionValue
                )
                let reservations = try await context.perform {
                    let durableRevision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                if schema.version >= Self.configurationRegistryWriterSchemaVersion {
                        try Self.validateConfigurationRegistryRowsForOpen(
                            schema: schema,
                            installationID: installationID,
                            storeRevision: durableRevision,
                            in: context
                        )
                        let state = try ConfigurationGenerationAdmissionStorage.read(
                            schema: schema, installation: installationID, storeRevision: durableRevision, in: context
                        )
                        _ = try ConfigurationGenerationAdmissionStorage.committedReceipts(in: state, schema: schema, context: context)
                    }
                    return try Self.readRecoveryRows(
                        schema: schema, installationID: installationID, revision: durableRevision, in: context
                    )
                }
                await PrivateStoreProcessGate.shared.restoreReservations(
                    for: installationID,
                    authority: migrationAuthority,
                    identities: reservations.identities,
                    revokedSigningKeys: reservations.revokedSigningKeys
                )
                container = persistentContainer
                writerContext = context
                storeAuthority = migrationAuthority
                activeStoreURL = storeURL
                coordinatorTransferred = true
                authorityTransferred = true
                if requiresApplicationOwnerAdmission { applicationStoreMustExist = true }
                return .ready(revision)
            } catch {
                if let failure = error as? Failure {
                    return failure.code == .integrityFailure ? .corrupt(failure) : .unavailable(failure)
                }
                return .corrupt(PrivateStoreFailure.make(.integrityFailure, phase: .acquiring))
            }
        }
    }

    private static func closePersistentContainer(
        _ container: NSPersistentContainer?,
        writerContext: NSManagedObjectContext?
    ) -> Bool {
        guard let container else { return true }
        if let writerContext {
            writerContext.performAndWait { writerContext.reset() }
        }
        container.viewContext.performAndWait { container.viewContext.reset() }
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores {
            do {
                try coordinator.remove(store)
            } catch {
                return false
            }
        }
        return coordinator.persistentStores.isEmpty
    }

    var installationIdentity: InstallationID { installationID }

    /// Validates the complete V1 authoritative row set before the V2 marker is allowed to exist.
    /// The validation is read-only and bounded; no legacy row is normalized or rewritten.
    static func validatePersistentRowsForWriterUpgrade(
        at url: URL,
        installationID: InstallationID,
        schema: StoreSchema,
        model: NSManagedObjectModel
    ) throws {
        guard schema.version == StoreMigrator.currentSchemaVersion
                || Self.supportsRecoveryProtocol(schema.version) else {
            throw StoreMigrationError.invalidMigrationEvidence
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let persistentStore = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: [NSReadOnlyPersistentStoreOption: true,
                      NSMigratePersistentStoresAutomaticallyOption: false,
                      NSInferMappingModelAutomaticallyOption: false]
        )
        defer { try? coordinator.remove(persistentStore) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let metadataRequest = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            metadataRequest.fetchLimit = 2
            let metadataRows = try context.fetch(metadataRequest)
            guard metadataRows.count == 1, let metadata = metadataRows.first,
                  metadata.value(forKey: "key") as? String == "schema",
                  metadata.value(forKey: "schemaID") as? String == schema.id.rawValue.uuidString,
                  metadata.value(forKey: "schemaVersion") as? Int64 == Int64(schema.version),
                  metadata.value(forKey: "installationID") as? String == installationID.rawValue.uuidString,
                  let storeRevision = parseRevision(metadata.value(forKey: "revisionValue")) else {
                throw StoreMigrationError.invalidSnapshot
            }
            let scopeRequest = NSFetchRequest<NSManagedObject>(entityName: "ScopeRevision")
            scopeRequest.fetchLimit = 100_001
            scopeRequest.sortDescriptors = [NSSortDescriptor(key: "scopeKey", ascending: true)]
            let scopeRows = try context.fetch(scopeRequest)
            guard scopeRows.count <= 100_000 else { throw StoreMigrationError.invalidMigrationEvidence }
            var revisions: [String: UInt64] = [:]
            for row in scopeRows {
                guard let key = row.value(forKey: "scopeKey") as? String,
                      let scopeData = row.value(forKey: "scopeData") as? Data,
                      let generationsData = row.value(forKey: "generationsData") as? Data,
                      let rawRevision = row.value(forKey: "revisionValue") as? String,
                      let revision = UInt64(rawRevision),
                      row.value(forKey: "schemaID") as? String == schema.id.rawValue.uuidString,
                      row.value(forKey: "schemaVersion") as? Int64 == Int64(schema.version) else {
                    throw StoreMigrationError.invalidSnapshot
                }
                let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                guard scope.installationID == installationID,
                      try PrivatePersistenceKey.scope(scope, generations: generations) == key,
                      try PrivatePersistenceKey.encode(scope) == scopeData,
                      try PrivatePersistenceKey.encode(generations) == generationsData,
                      (try? StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
                                          scope: scope, generations: generations, value: revision)) != nil,
                      revisions.updateValue(revision, forKey: key) == nil else {
                    throw StoreMigrationError.invalidSnapshot
                }
            }

            try ConfigurationGenerationAdmissionStorage.verifyGenesis(
                schema: schema, installation: installationID, storeRevision: storeRevision, in: context
            )
            // Recovery records use either source scope revisions or the installation revision,
            // depending on their kind. Validate their exact keys and revision domains together.
            _ = try readRecoveryRows(
                schema: schema, installationID: installationID, revision: storeRevision, in: context
            )
            let recordRequest = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            recordRequest.fetchLimit = 100_001
            recordRequest.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            let rows = try context.fetch(recordRequest)
            guard rows.count <= 100_000 else { throw StoreMigrationError.invalidMigrationEvidence }
            var recordKeys = Set<String>()
            for row in rows {
                guard let key = row.value(forKey: "keyFingerprint") as? String,
                      !key.isEmpty, key.utf8.count <= 512, recordKeys.insert(key).inserted,
                      let ownerCode = row.value(forKey: "ownerCode") as? Int16,
                      let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                      let scopeData = row.value(forKey: "scopeData") as? Data,
                      let generationsData = row.value(forKey: "generationsData") as? Data,
                      let operationData = row.value(forKey: "operationData") as? Data,
                      let rawRevision = row.value(forKey: "recordRevision") as? String,
                      let recordRevision = UInt64(rawRevision),
                      recordRevision > 0 || typeCode == ConfigurationGenerationAdmissionStorage.stateCode,
                      let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                      let payload = row.value(forKey: "payload") as? Data,
                      payload.count <= Self.maximumEncodedRecordBytes else {
                    throw StoreMigrationError.invalidSnapshot
                }
                if RecoveryRecordKind(rawValue: typeCode) != nil { continue }
                if typeCode == ConfigurationGenerationAdmissionStorage.stateCode
                    || typeCode == 118 {
                    guard schema.version >= Self.generationAdmissionWriterSchemaVersion,
                          ownerCode == Int16.min else { throw StoreMigrationError.invalidSnapshot }
                    continue
                }
                if typeCode == PrivateOwnerRecordCodec.providerRegistryTypeCode {
                    guard schema.version >= Self.configurationRegistryWriterSchemaVersion,
                          ownerCode == PrivatePersistenceKey.ownerCode(.configuration) else {
                        throw StoreMigrationError.invalidSnapshot
                    }
                    continue
                }

                let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                guard scope.installationID == installationID,
                      try PrivatePersistenceKey.encode(scope) == scopeData,
                      try PrivatePersistenceKey.encode(generations) == generationsData,
                      try PrivatePersistenceKey.encode(operation) == operationData,
                      let scopeKey = try? PrivatePersistenceKey.scope(scope, generations: generations),
                      revisions[scopeKey].map({ recordRevision <= $0 }) == true else {
                    throw StoreMigrationError.invalidSnapshot
                }

                if let owner = Self.owner(forPersistenceCode: ownerCode),
                   (1...18).contains(typeCode)
                   || (schema.version >= Self.identityBindingWriterSchemaVersion
                       && typeCode == PrivateOwnerRecordCodec.identityKeyBindingTypeCode)
                   || (schema.version >= Self.identityLifecycleWriterSchemaVersion
                       && typeCode == PrivateOwnerRecordCodec.identityLifecycleTypeCode)
                   || (schema.version >= Self.portalAppIDWriterSchemaVersion
                       && typeCode == PrivateOwnerRecordCodec.portalAppIDTypeCode)
                   || (Self.supportsRecoveryProtocol(schema.version)
                       && typeCode == PrivateOwnerRecordCodec.configurationRetentionTypeCode) {
                    guard key.utf8.count == 64 else { throw StoreMigrationError.invalidSnapshot }
                    let record = try PrivateOwnerRecordCodec.decode(typeCode: typeCode, version: codecVersion, payload: payload)
                    let expectedKey: String
                    if case .configuration(let snapshot) = record,
                       try PrivateOwnerRecordCodec.configurationSnapshot(
                           typeCode: typeCode, version: codecVersion, payload: payload
                       ).requestDigest != nil {
                        expectedKey = try PrivatePersistenceKey.configurationSnapshot(id: snapshot.id, scope: snapshot.scope)
                    } else {
                        expectedKey = try PrivatePersistenceKey.record(record.key)
                    }
                    guard record.owner == owner, key == expectedKey else {
                        throw StoreMigrationError.invalidSnapshot
                    }
                    try record.validate(owner: owner, operation: operation, scope: scope, generations: generations)
                    continue
                }
                guard ownerCode == Int16.min else { throw StoreMigrationError.invalidSnapshot }
                if typeCode == 0 {
                    guard key == Self.commitLedgerKey(for: scopeKey), codecVersion == 1, payload.count <= 4_096 else {
                        throw StoreMigrationError.invalidSnapshot
                    }
                    let ledger = try PrivatePersistenceKey.decode(PrivateCommitLedger.self, from: payload)
                    let (next, overflow) = ledger.expectedRevision.addingReportingOverflow(1)
                    guard !overflow, ledger.operation == operation,
                          ledger.resultingRevision == recordRevision, ledger.resultingRevision == next else {
                        throw StoreMigrationError.invalidSnapshot
                    }
                    continue
                }
                guard let kind = JournalRecordKind(rawValue: typeCode),
                      codecVersion == JournalStorageEnvelope.currentVersion else {
                    throw StoreMigrationError.invalidSnapshot
                }
                let envelope = try JournalStorageCodec.decode(JournalStorageEnvelope.self, from: payload)
                try envelope.validate(kind: kind)
                try validateJournalPayloadForWriterUpgrade(
                    envelope.payload, kind: kind, key: key, scope: scope, generations: generations, operation: operation
                )
            }
            try Self.validateProviderRegistryCompanions(
                ownerRows: rows,
                schema: schema,
                installationID: installationID
            )
        }
    }

    /// Validates the bounded provider-registry companion set after Core Data opens the store.
    /// This deliberately does not run the full writer-upgrade validator on every normal open:
    /// that validator is migration-only and also examines unrelated legacy/journal records.
    private static func validateConfigurationRegistryRowsForOpen(
        schema: StoreSchema,
        installationID: InstallationID,
        storeRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws {
        guard schema.version >= Self.configurationRegistryWriterSchemaVersion else {
            throw StoreMigrationError.invalidSnapshot
        }

        let configurationType = PrivateOwnerRecordCodec.configurationSnapshotTypeCode
        let registryType = PrivateOwnerRecordCodec.providerRegistryTypeCode
        var ownerRows: [NSManagedObject] = []

        for typeCode in [configurationType, registryType] {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = Self.maximumConfigurationRows + 1
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            request.predicate = NSPredicate(format: "recordTypeCode == %d", typeCode)
            let rows = try context.fetch(request)
            guard rows.count <= Self.maximumConfigurationRows else {
                throw StoreMigrationError.invalidSnapshot
            }
            ownerRows.append(contentsOf: rows)
        }

        var seenKeys = Set<String>()
        for row in ownerRows {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  key.utf8.count == 64,
                  seenKeys.insert(key).inserted,
                  row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
                  let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                  typeCode == configurationType || typeCode == registryType,
                  let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let rawRecordRevision = row.value(forKey: "recordRevision") as? String,
                  let recordRevision = UInt64(rawRecordRevision),
                  recordRevision > 0,
                  String(recordRevision) == rawRecordRevision,
                  recordRevision <= storeRevision,
                  let payload = row.value(forKey: "payload") as? Data,
                  payload.count <= Self.maximumEncodedRecordBytes else {
                throw StoreMigrationError.invalidSnapshot
            }

            let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
            let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
            let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
            guard scope.installationID == installationID,
                  try PrivatePersistenceKey.encode(scope) == scopeData,
                  try PrivatePersistenceKey.encode(generations) == generationsData,
                  try PrivatePersistenceKey.encode(operation) == operationData,
                  (try? StoreRevision(
                    schemaID: schema.id,
                    schemaVersion: schema.version,
                    scope: scope,
                    generations: generations,
                    value: recordRevision
                  )) != nil else {
                throw StoreMigrationError.invalidSnapshot
            }
            let scopeKey = try PrivatePersistenceKey.scope(scope, generations: generations)
            let scopeRevision = try Self.currentRevision(
                for: scopeKey,
                scopeBytes: scopeData,
                generationsBytes: generationsData,
                schema: schema,
                in: context
            )
            guard recordRevision <= scopeRevision else {
                throw StoreMigrationError.invalidSnapshot
            }

            switch typeCode {
            case configurationType:
                let record = try PrivateOwnerRecordCodec.decode(
                    typeCode: typeCode,
                    version: codecVersion,
                    payload: payload
                )
                let storedConfiguration = try PrivateOwnerRecordCodec.configurationSnapshot(
                    typeCode: typeCode,
                    version: codecVersion,
                    payload: payload
                )
                guard case .configuration(let snapshot) = record else {
                    throw StoreMigrationError.invalidSnapshot
                }
                let expectedKey: String
                if storedConfiguration.requestDigest != nil {
                    expectedKey = try PrivatePersistenceKey.configurationSnapshot(id: snapshot.id, scope: snapshot.scope)
                } else {
                    expectedKey = try PrivatePersistenceKey.record(.configuration(snapshot.id))
                }
                guard snapshot.scope.identity == scope, expectedKey == key else {
                    throw StoreMigrationError.invalidSnapshot
                }
                try record.validate(
                    owner: .configuration,
                    operation: operation,
                    scope: scope,
                    generations: generations
                )
            case registryType:
                let snapshotID = try PrivateOwnerRecordCodec.providerRegistrySnapshotID(
                    typeCode: typeCode,
                    version: codecVersion,
                    payload: payload
                )
                let settingScope = try SettingScope(identity: scope)
                guard snapshotID.scope == scope,
                      settingScope.kind == .global,
                      try PrivatePersistenceKey.providerRegistryCompanion(snapshotID: snapshotID) == key else {
                    throw StoreMigrationError.invalidSnapshot
                }
                let registry = try PrivateOwnerRecordCodec.providerRegistry(
                    typeCode: typeCode,
                    version: codecVersion,
                    payload: payload,
                    snapshotID: snapshotID
                )
                guard try ProviderRegistrySnapshot(entries: registry.entries) == registry else {
                    throw StoreMigrationError.invalidSnapshot
                }
            default:
                throw StoreMigrationError.invalidSnapshot
            }
        }

        try Self.validateProviderRegistryCompanions(
            ownerRows: ownerRows,
            schema: schema,
            installationID: installationID
        )
    }

    private static func validateProviderRegistryCompanions(
        ownerRows: [NSManagedObject],
        schema: StoreSchema,
        installationID: InstallationID
    ) throws {
        let configurationRows = ownerRows.filter {
            $0.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration)
                && $0.value(forKey: "recordTypeCode") as? Int16 == PrivateOwnerRecordCodec.configurationSnapshotTypeCode
        }
        let companions = ownerRows.filter {
            $0.value(forKey: "recordTypeCode") as? Int16 == PrivateOwnerRecordCodec.providerRegistryTypeCode
        }
        guard schema.version >= PrivateStore.configurationRegistryWriterSchemaVersion || companions.isEmpty else {
            throw StoreMigrationError.invalidSnapshot
        }
        guard schema.version >= PrivateStore.configurationRegistryWriterSchemaVersion else { return }

        var companionByKey: [String: NSManagedObject] = [:]
        for row in companions {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  companionByKey.updateValue(row, forKey: key) == nil else {
                throw StoreMigrationError.invalidSnapshot
            }
        }
        var expectedKeys = Set<String>()
        for row in configurationRows {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let revision = row.value(forKey: "recordRevision") as? String,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data else {
                throw StoreMigrationError.invalidSnapshot
            }
            let stored = try PrivateOwnerRecordCodec.configurationSnapshot(
                typeCode: PrivateOwnerRecordCodec.configurationSnapshotTypeCode,
                version: version,
                payload: payload
            )
            let snapshot = try stored.value
            let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
            let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
            let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
            guard snapshot.scope.identity == scope, scope.installationID == installationID else {
                throw StoreMigrationError.invalidSnapshot
            }
            guard snapshot.scope.kind == .global else { continue }

            let companionKey = try PrivatePersistenceKey.providerRegistryCompanion(snapshotID: snapshot.id)
            guard expectedKeys.insert(companionKey).inserted,
                  let companion = companionByKey[companionKey],
                  companion.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
                  companion.value(forKey: "scopeData") as? Data == scopeData,
                  companion.value(forKey: "generationsData") as? Data == generationsData,
                  companion.value(forKey: "operationData") as? Data == operationData,
                  companion.value(forKey: "recordRevision") as? String == revision,
                  let companionType = companion.value(forKey: "recordTypeCode") as? Int16,
                  let companionVersion = companion.value(forKey: "codecVersion") as? Int64,
                  let companionPayload = companion.value(forKey: "payload") as? Data,
                  companionType == PrivateOwnerRecordCodec.providerRegistryTypeCode else {
                throw StoreMigrationError.invalidSnapshot
            }
            let decodedID = try PrivateOwnerRecordCodec.providerRegistrySnapshotID(
                typeCode: companionType, version: companionVersion, payload: companionPayload
            )
            guard decodedID == snapshot.id,
                  try PrivateOwnerRecordCodec.providerRegistry(
                    typeCode: companionType, version: companionVersion,
                    payload: companionPayload, snapshotID: snapshot.id
                  ).entries.count <= ProviderRegistrySnapshot.maximumEntries else {
                throw StoreMigrationError.invalidSnapshot
            }
            _ = key
            _ = generations
            _ = operation
        }
        guard Set(companionByKey.keys) == expectedKeys else { throw StoreMigrationError.invalidSnapshot }
    }

    private static func validateJournalPayloadForWriterUpgrade(
        _ bytes: Data, kind: JournalRecordKind, key: String, scope: Scope,
        generations: ContextGenerations, operation: OperationIdentity
    ) throws {
        let installation = scope.installationID
        switch kind {
        case .operation:
            let row = try JournalStorageCodec.decode(JournalStoredOperation.self, from: bytes)
            let snapshot = try JournalStorageCodec.snapshot(from: row.snapshot)
            guard let owner = OperationOwner(rawValue: row.owner),
                  row.operationID == operation.operationID, snapshot.attemptID == operation.attemptID,
                  row.lockKey == conflictKey(for: snapshot.plan),
                  key == JournalStorageCodec.operationKey(installation, row.operationID) else {
                throw StoreMigrationError.invalidSnapshot
            }
            try validateStoredOperation(row, snapshot: snapshot, owner: owner, scope: scope, generations: generations)
            _ = try JournalStorageCodec.installedState(from: row.installedState)
        case .requestIndex:
            let row = try JournalStorageCodec.decode(JournalStoredRequestIndex.self, from: bytes)
            guard row.operationID == operation.operationID, row.scope == scope, row.generations == generations,
                  OperationOwner(rawValue: row.owner) != nil,
                  key == JournalStorageCodec.requestKey(installation, row.requestID) else {
                throw StoreMigrationError.invalidSnapshot
            }
            _ = try row.planVersion.reconstruct()
        case .conflictLock:
            let row = try JournalStorageCodec.decode(JournalStoredConflictLock.self, from: bytes)
            // An inherited child may be the writer of the lock row, so the row's operation
            // and scope revision do not necessarily identify the lock's root operation.
            guard row.key.installationID == installation, row.rootScope.installationID == installation,
                  row.rootScope.deviceID == row.key.deviceID, key == (try JournalStorageCodec.lockKey(row.key)),
                  OperationOwner(rawValue: row.rootOwner) != nil, OperationKind(rawValue: row.rootKind) != nil,
                  OperationState(rawValue: row.rootState) != nil,
                  row.inheritedChildren.allSatisfy({
                      OperationOwner(rawValue: $0.owner) != nil && OperationState(rawValue: $0.state) != nil
                  }), Set(row.inheritedChildren.map(\.operationID)).count == row.inheritedChildren.count else {
                throw StoreMigrationError.invalidSnapshot
            }
        case .committedEvent, .outbox:
            let event: CommittedOperationEvent
            let matchesRow: Bool
            if kind == .committedEvent {
                let row = try JournalStorageCodec.decode(JournalStoredCommittedEvent.self, from: bytes)
                event = try JournalStorageCodec.committedEvent(from: row.archive)
                matchesRow = row.operationID == event.operationID && row.revision == event.committedRevision
                    && row.owner == event.owner.rawValue && row.scope == scope && row.generations == generations
                    && key == JournalStorageCodec.eventKey(row.operationID, row.revision)
            } else {
                let row = try JournalStorageCodec.decode(JournalStoredOutbox.self, from: bytes)
                event = try JournalStorageCodec.committedEvent(from: row.committedEvent)
                matchesRow = row.operationID == event.operationID && row.revision == event.committedRevision
                    && row.owner == event.owner.rawValue && row.scope == scope && row.generations == generations
                    && key == JournalStorageCodec.outboxKey(row.operationID, row.revision)
                _ = try JournalStorageCodec.installedState(from: row.installedState)
            }
            guard matchesRow, event.operationID == operation.operationID, event.attemptID == operation.attemptID,
                  event.terminalSnapshot.map({ $0.scope == scope }) ?? true, event.generations == generations else {
                throw StoreMigrationError.invalidSnapshot
            }
        case .recoveryProposal:
            let row = try JournalStorageCodec.decode(JournalStoredRecoveryProposal.self, from: bytes)
            let plan = try JournalStorageCodec.decode(JournalRecoveryPlanArchive.self, from: row.plan)
            guard row.operationID == operation.operationID, plan.operationID == row.operationID,
                  plan.attemptID == operation.attemptID, plan.id == row.planID, plan.owner == row.owner,
                  OperationOwner(rawValue: row.owner) != nil, RecoveryPlanAction(rawValue: plan.action) != nil,
                  row.scope == scope, plan.scope == scope, row.generations == generations, plan.generations == generations,
                  key == JournalStorageCodec.recoveryKey(row.operationID, row.planID) else {
                throw StoreMigrationError.invalidSnapshot
            }
            _ = try plan.planVersion.reconstruct()
        case .parentLockCapability:
            let row = try JournalStorageCodec.decode(JournalStoredParentLockCapability.self, from: bytes)
            guard row.scope == scope, row.generations == generations, row.proofDigest.count == 32,
                  row.owner == OperationOwner.backups.rawValue, row.conflictKey.installationID == installation,
                  key == JournalStorageCodec.parentLockCapabilityKey(row.parentOperationID, row.childOperationID, row.childAttemptID) else {
                throw StoreMigrationError.invalidSnapshot
            }
            _ = try row.parentPlanVersion.reconstruct()
            _ = try row.childPlanVersion.reconstruct()
        case .consumerAcknowledgement:
            let row = try JournalStorageCodec.decode(JournalStoredConsumerAcknowledgement.self, from: bytes)
            guard let owner = OperationOwner(rawValue: row.owner),
                  row.operationID == operation.operationID, row.attemptID == operation.attemptID,
                  row.scope == scope, row.generations == generations, row.cursor.rawValue > 0,
                  (row.acknowledgedEventDigest == nil) != (row.resynchronizedSnapshotDigest == nil),
                  (row.acknowledgedEventDigest?.count ?? 32) == 32,
                  (row.resynchronizedSnapshotDigest?.count ?? 32) == 32,
                  key == (try JournalStorageCodec.consumerAcknowledgementKey(
                    installationID: installation, consumer: row.consumer, owner: owner,
                    operationID: row.operationID, scope: scope, generations: generations
                  )) else {
                throw StoreMigrationError.invalidSnapshot
            }
        }
    }

    /// CASes the V1 writer marker and every scope schema marker in one Core Data save. Existing
    /// journal/outbox/cursor and owner rows are untouched byte-for-byte.
    static func applyWriterProtocolVersion(
        at url: URL,
        installationID: InstallationID,
        schemaID: StoreSchemaID,
        sourceVersion: UInt32,
        destinationVersion: UInt32,
        model: NSManagedObjectModel
    ) throws {
        guard Self.supportsRecoveryProtocol(destinationVersion),
              sourceVersion == destinationVersion - 1 else {
            throw StoreMigrationError.unsupportedRoute(source: sourceVersion, destination: destinationVersion)
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: [NSMigratePersistentStoresAutomaticallyOption: false,
                      NSInferMappingModelAutomaticallyOption: false,
                      NSSQLitePragmasOption: ["journal_mode": "WAL", "synchronous": "FULL"]]
        )
        defer { try? coordinator.remove(store) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let metadataRequest = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            metadataRequest.fetchLimit = 2
            let metadataRows = try context.fetch(metadataRequest)
            guard metadataRows.count == 1, let metadata = metadataRows.first,
                  metadata.value(forKey: "key") as? String == "schema",
                  metadata.value(forKey: "schemaID") as? String == schemaID.rawValue.uuidString,
                  metadata.value(forKey: "schemaVersion") as? Int64 == Int64(sourceVersion),
                  metadata.value(forKey: "installationID") as? String == installationID.rawValue.uuidString,
                  let storeRevision = parseRevision(metadata.value(forKey: "revisionValue")) else {
                throw StoreMigrationError.invalidSnapshot
            }
            let (nextRevision, overflow) = storeRevision.addingReportingOverflow(1)
            guard !overflow else { throw StoreMigrationError.invalidMigrationEvidence }
            let scopeRequest = NSFetchRequest<NSManagedObject>(entityName: "ScopeRevision")
            scopeRequest.fetchLimit = 100_001
            let scopeRows = try context.fetch(scopeRequest)
            guard scopeRows.count <= 100_000 else { throw StoreMigrationError.invalidMigrationEvidence }
            for row in scopeRows {
                guard row.value(forKey: "schemaID") as? String == schemaID.rawValue.uuidString,
                      row.value(forKey: "schemaVersion") as? Int64 == Int64(sourceVersion),
                      let scopeData = row.value(forKey: "scopeData") as? Data,
                      let generationsData = row.value(forKey: "generationsData") as? Data,
                      let key = row.value(forKey: "scopeKey") as? String,
                      let rawRevision = row.value(forKey: "revisionValue") as? String,
                      UInt64(rawRevision) != nil else { throw StoreMigrationError.invalidSnapshot }
                let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                guard scope.installationID == installationID,
                      try PrivatePersistenceKey.scope(scope, generations: generations) == key,
                      try PrivatePersistenceKey.encode(scope) == scopeData,
                      try PrivatePersistenceKey.encode(generations) == generationsData else {
                    throw StoreMigrationError.invalidSnapshot
                }
                row.setValue(Int64(destinationVersion), forKey: "schemaVersion")
            }
            if sourceVersion == Self.generationAdmissionWriterSchemaVersion,
               destinationVersion == Self.configurationRegistryWriterSchemaVersion {
                try Self.migrateLegacyProviderRegistryCompanions(
                    installationID: installationID,
                    in: context
                )
            }
            metadata.setValue(Int64(destinationVersion), forKey: "schemaVersion")
            metadata.setValue(String(nextRevision), forKey: "revisionValue")
            if destinationVersion == Self.generationAdmissionWriterSchemaVersion {
                let schema = try StoreSchema(id: schemaID, version: destinationVersion, minimumReadableVersion: sourceVersion)
                try ConfigurationGenerationAdmissionStorage.write(
                    ConfigurationGenerationAdmissionState(schema: schema, installationID: installationID, storeRevision: nextRevision),
                    in: context
                )
            }
            try context.save()
        }
    }

    /// V3 stored only the immutable scalar configuration row. V4 materializes a same-transaction,
    /// empty type-20 row for each legacy global snapshot so "no saved providers" differs from a
    /// missing or corrupt companion. The V1 scalar payload and every admission record remain
    /// untouched; migration adds only the metadata required to represent the accepted V4 value.
    private static func migrateLegacyProviderRegistryCompanions(
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 100_001
        request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
        request.predicate = NSPredicate(
            format: "recordTypeCode == %d OR recordTypeCode == %d",
            Int(PrivateOwnerRecordCodec.configurationSnapshotTypeCode),
            Int(PrivateOwnerRecordCodec.providerRegistryTypeCode)
        )
        let rows = try context.fetch(request)
        guard rows.count <= 100_000,
              !rows.contains(where: { $0.value(forKey: "recordTypeCode") as? Int16 == PrivateOwnerRecordCodec.providerRegistryTypeCode }) else {
            throw StoreMigrationError.invalidSnapshot
        }
        for row in rows {
            guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
                  row.value(forKey: "recordTypeCode") as? Int16 == PrivateOwnerRecordCodec.configurationSnapshotTypeCode,
                  let fingerprint = row.value(forKey: "keyFingerprint") as? String,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let rawRevision = row.value(forKey: "recordRevision") as? String,
                  let recordRevision = UInt64(rawRevision), recordRevision > 0,
                  let codecVersion = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data,
                  payload.count <= maximumEncodedRecordBytes else {
                throw StoreMigrationError.invalidSnapshot
            }
            let stored = try PrivateOwnerRecordCodec.configurationSnapshot(
                typeCode: PrivateOwnerRecordCodec.configurationSnapshotTypeCode,
                version: codecVersion,
                payload: payload
            )
            let snapshot = try stored.value
            let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
            let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
            let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
            guard scope.installationID == installationID,
                  snapshot.scope.identity == scope,
                  try PrivatePersistenceKey.encode(scope) == scopeData,
                  try PrivatePersistenceKey.encode(generations) == generationsData,
                  try PrivatePersistenceKey.encode(operation) == operationData,
                  fingerprint == (stored.requestDigest == nil
                    ? try PrivatePersistenceKey.record(.configuration(snapshot.id))
                    : try PrivatePersistenceKey.configurationSnapshot(id: snapshot.id, scope: snapshot.scope)) else {
                throw StoreMigrationError.invalidSnapshot
            }
            guard snapshot.scope.kind == .global else { continue }
            guard case .configuration(let existing) = try PrivateOwnerRecordCodec.decode(
                typeCode: PrivateOwnerRecordCodec.configurationSnapshotTypeCode,
                version: codecVersion,
                payload: payload
            ), existing.id == snapshot.id else {
                throw StoreMigrationError.invalidSnapshot
            }
            let key = try PrivatePersistenceKey.providerRegistryCompanion(snapshotID: snapshot.id)
            let encoded = try PrivateOwnerRecordCodec.encodeProviderRegistry(
                snapshotID: snapshot.id,
                registry: .empty
            )
            let companion = NSEntityDescription.insertNewObject(forEntityName: "OwnerRecord", into: context)
            companion.setValue(key, forKey: "keyFingerprint")
            companion.setValue(PrivatePersistenceKey.ownerCode(.configuration), forKey: "ownerCode")
            companion.setValue(encoded.recordTypeCode, forKey: "recordTypeCode")
            companion.setValue(encoded.version, forKey: "codecVersion")
            companion.setValue(scopeData, forKey: "scopeData")
            companion.setValue(generationsData, forKey: "generationsData")
            companion.setValue(operationData, forKey: "operationData")
            companion.setValue(rawRevision, forKey: "recordRevision")
            companion.setValue(encoded.data, forKey: "payload")
        }
    }

    private static func owner(forPersistenceCode code: Int16) -> StoreOwner? {
        switch code {
        case 1: .configuration
        case 2: .accounts
        case 3: .anisette
        case 4: .identities
        case 5: .provisioning
        case 6: .portal
        case 7: .devices
        case 8: .appManagement
        case 9: .catalog
        case 10: .artifacts
        case 11: .backups
        case 12: .operations
        case 13: .notifications
        case 14: .widgets
        case 15: .accountTransfer
        default: nil
        }
    }

    private static func cleanupDispatchKey(
        installationID: InstallationID,
        identity: ResourceCleanupIdentity
    ) -> String {
        let resource = JournalRecoveryResourceArchive(identity.resource)
        let stable = ResourceCleanupDispatchRecord.stableIdentity(
            resource: resource, operation: identity.operation, requestID: identity.requestID.rawValue
        )
        return RecoveryRecordCodec.key(
            kind: .cleanupDispatch,
            identity: "\(installationID.rawValue.uuidString.lowercased()):\(stable)"
        )
    }

    private static func loadCleanupDispatchRecord(
        _ identity: ResourceCleanupIdentity,
        installationID: InstallationID,
        maximumStoreRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> ResourceCleanupDispatchRecord? {
        let key = cleanupDispatchKey(installationID: installationID, identity: identity)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: identity.operation,
                                           scope: identity.resource.key.partition.scope)
        }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.cleanupDispatch.rawValue,
              row.value(forKey: "codecVersion") as? Int64 == 1,
              let rawRevision = row.value(forKey: "recordRevision") as? String,
              let rowRevision = UInt64(rawRevision), rowRevision > 0, rowRevision <= maximumStoreRevision,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data,
              payload.count <= RecoveryRecordCodec.maximumBytes else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: identity.operation,
                                           scope: identity.resource.key.partition.scope)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        let installationScope = try Scope(installationID: installationID)
        guard scope == installationScope, generations == ContextGenerations(), operation == identity.operation,
              try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              try PrivatePersistenceKey.encode(operation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: identity.operation,
                                           scope: identity.resource.key.partition.scope)
        }
        let record = try RecoveryRecordCodec.decode(
            ResourceCleanupDispatchRecord.self, from: payload, kind: .cleanupDispatch, key: key
        )
        _ = try record.validate(
            scope: scope, generations: generations, rowRevision: rowRevision,
            maximumStoreRevision: maximumStoreRevision
        )
        guard record.operation == identity.operation,
              record.requestID == identity.requestID.rawValue,
              record.resource == JournalRecoveryResourceArchive(identity.resource) else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: identity.operation,
                                           scope: identity.resource.key.partition.scope)
        }
        return record
    }

    private static func isExactCleanupRetry(
        _ record: ResourceCleanupDispatchRecord,
        request: ResourceCleanupStoreRequest
    ) -> Bool {
        let identity = request.identity
        guard record.operation == identity.operation,
              record.requestID == identity.requestID.rawValue,
              record.resource == JournalRecoveryResourceArchive(identity.resource),
              request.expectedStoreRevision.value < UInt64.max else { return false }
        let expected = request.expectedStoreRevision.value
        switch request.mutation {
        case .propose(let digest):
            return record.phase == .proposed && record.proposedStoreRevision == expected
                && record.recoverySessionID == request.recoverySessionID && record.attestationDigest == digest
        case .authorize(let registrationID, let instanceID, let revision,
                         let approvalID, let approvalDigest, let proofDigest):
            return record.phase == .authorized && record.appliedStoreRevision == expected + 1
                && record.recoverySessionID == request.recoverySessionID
                && record.ownerRegistrationID == registrationID
                && record.ownerRegistrationInstanceID == instanceID
                && record.ownerRegistrationRevision == revision
                && record.ownerApprovalID == approvalID
                && record.ownerApprovalDigest == approvalDigest
                && record.authorizationProofDigest == proofDigest
        case .reserve:
            return record.phase == .pending && record.appliedStoreRevision == expected + 1
                && record.recoverySessionID == request.recoverySessionID
        case .complete(let evidence):
            return record.phase == .completed && record.appliedStoreRevision == expected + 1
                && record.completionReceiptID == evidence.receiptID
                && record.completionEvidenceDigest == evidence.evidenceDigest
        case .fail(let failure, let evidence):
            return record.phase == .failed && record.appliedStoreRevision == expected + 1
                && record.failure == failure && record.failureEvidence == evidence
        case .failTargetIntact(let failure, let evidence):
            return record.phase == .failed && record.appliedStoreRevision == expected + 1
                && record.failure == failure
                && record.failureEvidence == .verifiedTargetIntact(
                    receiptID: evidence.receiptID,
                    evidenceDigest: evidence.evidenceDigest
                )
        case .outcomeUnknown(let failure):
            return record.phase == .outcomeUnknown && record.appliedStoreRevision == expected + 1
                && record.failure == failure
        case .requireReconciliation(let failure):
            return record.phase == .reconciliationRequired && record.appliedStoreRevision == expected + 1
                && record.failure == failure
        case .beginDispatch:
            // An executing receipt may already have crossed the adapter boundary. Never treat
            // it as an idempotent dispatch request.
            return false
        }
    }

    private static func makeCleanupDispatchSuccessor(
        _ previous: ResourceCleanupDispatchRecord?,
        request: ResourceCleanupStoreRequest,
        nextStoreRevision: UInt64
    ) throws -> ResourceCleanupDispatchRecord {
        let identity = request.identity
        let operation = identity.operation
        let resource = JournalRecoveryResourceArchive(identity.resource)
        let requestID = identity.requestID.rawValue
        let priorPhase = previous?.phase
        let nextJournalRevision: UInt64
        if let previous {
            let (next, overflow) = previous.journalRevision.addingReportingOverflow(1)
            guard !overflow else {
                throw PrivateStoreFailure.make(.invariantViolation, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            nextJournalRevision = next
        } else {
            nextJournalRevision = 1
        }

        var phase: ResourceCleanupDispatchRecord.Phase
        var evidenceDigest: String
        var ownerID: UUID?
        var ownerInstanceID: UUID?
        var ownerRevision: UInt64?
        var ownerApprovalID: UUID?
        var ownerApprovalDigest: String?
        var proofDigest: String?
        var reservationID: UUID?
        var reservationStoreRevision: UInt64?
        var completionID: UUID?
        var completionEvidenceDigest: String?
        var executionStoreRevision: UInt64?
        var failure: Failure?
        var failureEvidence: ResourceCleanupDispatchRecord.FailureEvidence?
        let proposedStoreRevision: UInt64
        let recoverySessionID: UUID

        if let previous {
            evidenceDigest = previous.attestationDigest
            ownerID = previous.ownerRegistrationID
            ownerInstanceID = previous.ownerRegistrationInstanceID
            ownerRevision = previous.ownerRegistrationRevision
            ownerApprovalID = previous.ownerApprovalID
            ownerApprovalDigest = previous.ownerApprovalDigest
            proofDigest = previous.authorizationProofDigest
            reservationID = previous.reservationID
            reservationStoreRevision = previous.reservationStoreRevision
            completionID = nil
            completionEvidenceDigest = nil
            executionStoreRevision = previous.executionStoreRevision
            failure = nil
            failureEvidence = nil
            proposedStoreRevision = previous.proposedStoreRevision
            recoverySessionID = previous.recoverySessionID
        } else {
            evidenceDigest = ""
            ownerID = nil
            ownerInstanceID = nil
            ownerRevision = nil
            ownerApprovalID = nil
            ownerApprovalDigest = nil
            proofDigest = nil
            reservationID = nil
            reservationStoreRevision = nil
            completionID = nil
            completionEvidenceDigest = nil
            executionStoreRevision = nil
            failure = nil
            failureEvidence = nil
            proposedStoreRevision = request.expectedStoreRevision.value
            recoverySessionID = request.recoverySessionID
        }

        switch request.mutation {
        case .propose(let digest):
            guard previous == nil else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .proposed
            evidenceDigest = digest
        case .authorize(let registrationID, let instanceID, let registrationRevision,
                         let approvalID, let approvalDigest, let digest):
            guard priorPhase == .proposed, recoverySessionID == request.recoverySessionID,
                  registrationID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                  instanceID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                  registrationRevision > 0,
                  approvalID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                  ResourceCleanupDispatchRecord.validDigest(approvalDigest),
                  ResourceCleanupDispatchRecord.validDigest(digest) else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .authorized
            ownerID = registrationID
            ownerInstanceID = instanceID
            ownerRevision = registrationRevision
            ownerApprovalID = approvalID
            ownerApprovalDigest = approvalDigest
            proofDigest = digest
        case .reserve:
            guard priorPhase == .authorized, recoverySessionID == request.recoverySessionID else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .pending
            reservationID = operation.attemptID.rawValue
            reservationStoreRevision = nextStoreRevision
        case .beginDispatch:
            guard priorPhase == .pending, recoverySessionID == request.recoverySessionID else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .executing
            executionStoreRevision = nextStoreRevision
        case .complete(let evidence):
            guard priorPhase == .executing || priorPhase == .reconciliationRequired,
                  evidence.identity == identity,
                  evidence.receiptID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                  ResourceCleanupDispatchRecord.validDigest(evidence.evidenceDigest) else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .completed
            completionID = evidence.receiptID
            completionEvidenceDigest = evidence.evidenceDigest
            reservationID = nil
            reservationStoreRevision = nil
        case .fail(let requestedFailure, let evidence):
            guard let priorPhase else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            switch evidence {
            case .beforeDispatch:
                guard [.proposed, .authorized, .pending, .executing].contains(priorPhase),
                      [.unavailable, .cancelled].contains(requestedFailure.effectCertainty) else {
                    throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                                   scope: identity.resource.key.partition.scope)
                }
            case .targetIntact(let receiptID):
                _ = receiptID
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            case .verifiedTargetIntact:
                // Verified settlement evidence is accepted only through the dedicated
                // typed mutation so it cannot be smuggled through the legacy failure path.
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .failed
            failure = requestedFailure
            failureEvidence = evidence
            reservationID = nil
            reservationStoreRevision = nil
        case .failTargetIntact(let requestedFailure, let evidence):
            guard let previous,
                  (priorPhase == .executing || priorPhase == .reconciliationRequired),
                  requestedFailure.effectCertainty == .unavailable,
                  evidence.matches(previous, identity: identity) else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .failed
            failure = requestedFailure
            failureEvidence = .verifiedTargetIntact(
                receiptID: evidence.receiptID,
                evidenceDigest: evidence.evidenceDigest
            )
            reservationID = nil
            reservationStoreRevision = nil
        case .outcomeUnknown(let requestedFailure):
            guard priorPhase == .executing,
                  requestedFailure.code == .unknownOutcome,
                  requestedFailure.effectCertainty == .unknown else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .outcomeUnknown
            failure = requestedFailure
        case .requireReconciliation(let requestedFailure):
            guard priorPhase == .outcomeUnknown,
                  requestedFailure.code == .unknownOutcome || requestedFailure.code == .partialEffect,
                  [.unknown, .partial].contains(requestedFailure.effectCertainty) else {
                throw PrivateStoreFailure.make(.userRejected, operation: operation,
                                               scope: identity.resource.key.partition.scope)
            }
            phase = .reconciliationRequired
            failure = requestedFailure
        }

        let record = ResourceCleanupDispatchRecord(
            version: ResourceCleanupDispatchRecord.currentVersion,
            resource: resource,
            operation: operation,
            requestID: requestID,
            recoverySessionID: recoverySessionID,
            proposedStoreRevision: proposedStoreRevision,
            executionStoreRevision: executionStoreRevision,
            phase: phase,
            journalRevision: nextJournalRevision,
            appliedStoreRevision: nextStoreRevision,
            attestationDigest: evidenceDigest,
            ownerRegistrationID: ownerID,
            ownerRegistrationInstanceID: ownerInstanceID,
            ownerRegistrationRevision: ownerRevision,
            ownerApprovalID: ownerApprovalID,
            ownerApprovalDigest: ownerApprovalDigest,
            authorizationProofDigest: proofDigest,
            reservationID: reservationID,
            reservationStoreRevision: reservationStoreRevision,
            completionReceiptID: completionID,
            completionEvidenceDigest: completionEvidenceDigest,
            failure: failure,
            failureEvidence: failureEvidence
        )
        return record
    }

    private static func writeCleanupReservation(
        _ payload: RecoveryReservationPayload,
        revision: UInt64,
        context: NSManagedObjectContext
    ) throws {
        let key = RecoveryRecordCodec.key(kind: .reservation, identity: payload.identity.stableIdentity)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        guard try context.fetch(request).isEmpty else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: payload.operation, scope: payload.identity.scope)
        }
        try payload.validate(scope: payload.identity.scope, generations: payload.identity.generations)
        let row = NSManagedObject(entity: try entity(named: "OwnerRecord", in: context), insertInto: context)
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(RecoveryRecordKind.reservation.rawValue, forKey: "recordTypeCode")
        row.setValue(try PrivatePersistenceKey.encode(payload.identity.scope), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(payload.identity.generations), forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(payload.operation), forKey: "operationData")
        row.setValue(String(revision), forKey: "recordRevision")
        row.setValue(Int64(1), forKey: "codecVersion")
        row.setValue(try RecoveryRecordCodec.encode(payload, kind: .reservation, key: key), forKey: "payload")
    }

    private static func deleteCleanupReservation(
        _ payload: RecoveryReservationPayload,
        context: NSManagedObjectContext
    ) throws {
        let key = RecoveryRecordCodec.key(kind: .reservation, identity: payload.identity.stableIdentity)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count == 1,
              rows[0].value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.reservation.rawValue,
              let bytes = rows[0].value(forKey: "payload") as? Data,
              try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: bytes,
                                              kind: .reservation, key: key) == payload else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: payload.operation, scope: payload.identity.scope)
        }
        context.delete(rows[0])
    }

    private struct RecoveryRows {
        var count = 0
        var reservationIDs = Set<UUID>()
        var resolutionAttemptIDs = Set<UUID>()
        var identities: [RecoveryPhysicalResourceIdentity] = []
        var bindings: [RecoveryPhysicalResourceIdentity] = []
        var ownerBindings: [RecoveryBindingPayload] = []
        var inventoryIdentities: [RecoveryPhysicalResourceIdentity] = []
        var reservations: [UUID: RecoveryReservationPayload] = [:]
        var cleanupRecords: [String: ResourceCleanupDispatchRecord] = [:]
        var cleanupOperationIDs = Set<UUID>()
        var cleanupAttemptIDs = Set<UUID>()
        var cleanupRequestIDs = Set<UUID>()
        var cleanupApprovalIDs = Set<UUID>()
        var completedCleanupIdentities = Set<RecoveryPhysicalResourceIdentity>()
        var portalCertificateRecords: [String: PortalCertificateJournalRecord] = [:]
        var accountImports: [UUID: AccountImportRecord] = [:]
        var accountImportDecisionIDs = Set<DecisionID>()
        var portalEffectIDs = Set<EffectID>()
        var portalClaimIDs = Set<UUID>()
        var revokedSigningKeys: [RecoveryPhysicalResourceIdentity] = []
        var settledPortalIdentities: [IdentityID: PortalCertificateJournalIdentity] = [:]
    }

    /// Validates all persisted recovery rows before admitting a write or reopening a V2
    /// store. An unknown/corrupt row is a fail-closed condition, never an empty reservation set.
    private static func readRecoveryRows(
        schema: StoreSchema, installationID: InstallationID, revision storeRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> RecoveryRows {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 100_001
        request.predicate = NSPredicate(
            format: "recordTypeCode IN %@ OR keyFingerprint BEGINSWITH %@",
            RecoveryRecordKind.allCases.map { NSNumber(value: $0.rawValue) }, "!bystore-recovery-"
        )
        request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
        let rows = try context.fetch(request)
        guard rows.count <= 100_000 else { throw PrivateStoreFailure.make(.unavailable, phase: .acquiring) }
        guard rows.isEmpty || Self.supportsRecoveryProtocol(schema.version) else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        var keys = Set<String>()
        // All rows are checked against this store's installation below.
        var physicalIDs: [RecoveryPhysicalResourceIdentity.Storage: Set<UUID>] = [:]
        var result = RecoveryRows(count: rows.count)
        for row in rows {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  let ownerCode = row.value(forKey: "ownerCode") as? Int16,
                  ownerCode == Int16.min,
                  let rawKind = row.value(forKey: "recordTypeCode") as? Int16,
                  let kind = RecoveryRecordKind(rawValue: rawKind),
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let revision = parseRevision(row.value(forKey: "recordRevision")),
                  revision > 0, revision <= storeRevision,
                  let codecVersion = row.value(forKey: "codecVersion") as? Int64, codecVersion == 1,
                  let bytes = row.value(forKey: "payload") as? Data,
                  keys.insert(key).inserted else {
                throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
            }
            let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
            let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
            let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
            guard scope.installationID == installationID,
                  try PrivatePersistenceKey.encode(scope) == scopeData,
                  try PrivatePersistenceKey.encode(generations) == generationsData,
                  try PrivatePersistenceKey.encode(operation) == operationData else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
            switch kind {
            case .binding:
                let value = try RecoveryRecordCodec.decode(RecoveryBindingPayload.self, from: bytes, kind: kind, key: key)
                try value.validate(scope: scope, generations: generations)
                guard value.operation == operation, value.sourceRevision == revision,
                      key == RecoveryRecordCodec.key(kind: kind, identity: "\(value.sourceRecordDigest):\(value.identity.stableIdentity)") else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                result.bindings.append(value.identity)
                result.ownerBindings.append(value)
                result.inventoryIdentities.append(value.identity)
            case .reservation:
                let value = try RecoveryRecordCodec.decode(RecoveryReservationPayload.self, from: bytes, kind: kind, key: key)
                try value.validate(scope: scope, generations: generations)
                guard value.operation == operation,
                      key == RecoveryRecordCodec.key(kind: kind, identity: value.identity.stableIdentity),
                      value.expectedStoreRevision == revision - 1,
                      result.reservationIDs.insert(value.id).inserted,
                      physicalIDs[value.identity.storage, default: []].insert(value.identity.resourceID).inserted else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                result.identities.append(value.identity)
                result.reservations[value.id] = value
            case .journalOperationBinding:
                let value = try RecoveryRecordCodec.decode(
                    JournalStoredOperationBindings.self, from: bytes, kind: kind, key: key
                )
                try value.validate()
                guard value.operation == operation, OperationOwner(rawValue: value.owner) != nil,
                      value.scope == scope, value.generations == generations,
                      revision <= value.appliedStoreRevision,
                      value.appliedStoreRevision <= storeRevision,
                      key == operationBindingKey(operation) else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                if let legacyAttempt = value.resolutionAttemptID {
                    guard value.version == 1, result.resolutionAttemptIDs.insert(legacyAttempt).inserted else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                    }
                }
                for resolution in value.resolutions ?? [] {
                    guard resolution.appliedStoreRevision <= storeRevision,
                          result.resolutionAttemptIDs.insert(resolution.resolutionAttemptID).inserted else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                    }
                }
                for resource in value.resources {
                    result.inventoryIdentities.append(
                        try RecoveryPhysicalResourceIdentity.from(resource.value())
                    )
                }
            case .eventConsumerObligation:
                let value = try RecoveryRecordCodec.decode(
                    JournalStoredEventObligations.self, from: bytes, kind: kind, key: key
                )
                try value.validate()
                guard value.operation == operation, OperationOwner(rawValue: value.owner) != nil,
                      value.scope == scope, value.generations == generations,
                      revision <= value.appliedStoreRevision,
                      value.appliedStoreRevision <= storeRevision,
                      key == eventObligationKey(operation, revision: value.eventRevision) else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                if let legacyAttempt = value.resolutionAttemptID {
                    guard value.version == 1, result.resolutionAttemptIDs.insert(legacyAttempt).inserted else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                    }
                }
                for resolution in value.resolutions ?? [] {
                    guard resolution.appliedStoreRevision <= storeRevision,
                          result.resolutionAttemptIDs.insert(resolution.resolutionAttemptID).inserted else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                    }
                }
                for obligation in value.obligations {
                    result.inventoryIdentities.append(
                        try RecoveryPhysicalResourceIdentity.from(obligation.resource.value())
                    )
                }
            case .historicalClassification:
                let value = try RecoveryRecordCodec.decode(
                    HistoricalClassificationRecord.self, from: bytes, kind: kind, key: key
                )
                try value.validate(
                    expectedOperation: operation, expectedScope: scope,
                    rowRevision: value.originalRecordRevision, maximumStoreRevision: storeRevision
                )
                guard value.subject.operationID == operation.operationID,
                      value.generations == generations,
                      revision == value.appliedStoreRevision,
                      value.originalRecordRevision < revision,
                      key == RecoveryRecordCodec.key(
                        kind: .historicalClassification,
                        identity: "\(installationID.rawValue.uuidString.lowercased()):\(value.subject.stableIdentity)"
                      ) else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                try validateHistoricalClassificationSource(value, installationID: installationID, in: context)
                switch value.disposition {
                case .explicitlyMapped(let resources, _):
                    for resource in resources {
                        result.inventoryIdentities.append(
                            try RecoveryPhysicalResourceIdentity.from(resource.value())
                        )
                    }
                case .ownerVerifiedResolution(let evidence):
                    for resolution in evidence {
                        result.inventoryIdentities.append(
                            try RecoveryPhysicalResourceIdentity.from(resolution.resource.value())
                        )
                    }
                case .explicitlyResourceFree, .legacyUnknown, .unsupported, .corrupt,
                     .missingEvidence, .conflictingEvidence:
                    break
                }
            case .cleanupDispatch:
                let value = try RecoveryRecordCodec.decode(
                    ResourceCleanupDispatchRecord.self, from: bytes, kind: kind, key: key
                )
                let physical = try value.validate(
                    scope: scope, generations: generations, rowRevision: revision,
                    maximumStoreRevision: storeRevision
                )
                if let approvalID = value.ownerApprovalID,
                   !result.cleanupApprovalIDs.insert(approvalID).inserted {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: physical.scope)
                }
                guard value.operation == operation,
                      key == RecoveryRecordCodec.key(
                        kind: .cleanupDispatch,
                        identity: "\(installationID.rawValue.uuidString.lowercased()):\(value.stableIdentity)"
                      ),
                      result.cleanupOperationIDs.insert(operation.operationID.rawValue).inserted,
                      result.cleanupAttemptIDs.insert(operation.attemptID.rawValue).inserted,
                      result.cleanupRequestIDs.insert(value.requestID).inserted,
                      result.cleanupRecords[value.stableIdentity] == nil else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: physical.scope)
                }
                result.cleanupRecords[value.stableIdentity] = value
                if value.phase == .completed {
                    result.completedCleanupIdentities.insert(physical)
                }
            case .accountImport:
                let value = try RecoveryRecordCodec.decode(AccountImportRecord.self, from: bytes, kind: kind, key: key)
                try value.validate(maximumRevision: storeRevision)
                guard schema.version >= Self.accountImportWriterSchemaVersion,
                      value.key == key, value.scope == scope, value.generations == generations,
                      value.operation == operation, value.revision == revision,
                      result.accountImports.updateValue(value, forKey: value.transferID) == nil,
                      result.accountImportDecisionIDs.insert(value.decisionID).inserted,
                      let resource = RecoveryPhysicalResourceIdentity.from(value.material) else {
                    throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                if let approval = value.publicationDecisionID,
                   !result.accountImportDecisionIDs.insert(approval).inserted {
                    throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                result.inventoryIdentities.append(resource)
                if value.phase == .preparing || value.phase == .pending {
                    result.bindings.append(resource)
                }
                if value.phase != .published, let key = value.stagedSigningKey,
                   let physical = RecoveryPhysicalResourceIdentity.from(key) {
                    result.revokedSigningKeys.append(physical)
                    if value.phase == .pending { result.bindings.append(physical) }
                    result.inventoryIdentities.append(physical)
                }
            case .portalCertificateDispatch:
                let value = try RecoveryRecordCodec.decode(
                    PortalCertificateJournalRecord.self, from: bytes, kind: kind, key: key
                )
                try value.validate(rowRevision: revision, maximumRevision: storeRevision)
                guard schema.version >= Self.portalCertificateWriterSchemaVersion,
                      key == value.identity.key, value.identity.scope == scope,
                      value.identity.generations == generations, value.identity.operation == operation,
                      result.portalEffectIDs.insert(value.identity.effect).inserted,
                      schema.version >= Self.certificateRevocationWriterSchemaVersion
                          || (value.ownerLeafReference == nil && value.ownerSettlement == nil) else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                if let claim = value.claim, !result.portalClaimIDs.insert(claim.id).inserted {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
                result.portalCertificateRecords[key] = value
                if let settlement = value.ownerSettlement {
                    guard result.settledPortalIdentities.updateValue(value.identity, forKey: value.identity.identityID) == nil else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                    }
                    try validateRevocationReadback(value, settlement: settlement, schema: schema, in: context)
                    result.revokedSigningKeys.append(contentsOf: value.protectedResources)
                }
                if value.retainsProtection {
                    for identity in value.protectedResources {
                        guard physicalIDs[identity.storage, default: []].insert(identity.resourceID).inserted else {
                            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                        }
                        result.identities.append(identity)
                        result.inventoryIdentities.append(identity)
                    }
                }
            }
        }
        if schema.version >= Self.accountImportWriterSchemaVersion {
            // Earlier writers could associate key material before identity was verified.
            // Keep those bindings and withhold key use until the owning account is proven.
            var checkedAccounts = Set<AccountID>()
            var quarantined = Set<AccountID>()
            for binding in result.ownerBindings where binding.identity.family == .signingKeys {
                guard let account = binding.identity.scope.accountID else { continue }
                if checkedAccounts.insert(account).inserted,
                   try legacyUnverifiedAccount(account, installation: installationID, in: context) {
                    quarantined.insert(account)
                }
                if quarantined.contains(account) { result.revokedSigningKeys.append(binding.identity) }
            }
        }
        let currentOwnerBindings = Set(result.bindings)
        let completedHistoricalIdentities = result.completedCleanupIdentities.subtracting(currentOwnerBindings)
        let currentInventoryIdentities = Set(result.inventoryIdentities)
            .subtracting(completedHistoricalIdentities)
            .union(currentOwnerBindings)
        result.inventoryIdentities = Array(currentInventoryIdentities)
        var cleanupReservationIDs = Set<UUID>()
        for value in result.cleanupRecords.values where value.phase.requiresReservation {
            guard let reservationID = value.reservationID,
                  cleanupReservationIDs.insert(reservationID).inserted,
                  let reservation = result.reservations[reservationID],
                  let reservationStoreRevision = value.reservationStoreRevision,
                  reservation.identity == (try RecoveryPhysicalResourceIdentity.from(value.resource.value())),
                  reservation.operation == value.operation,
                  reservation.recoverySessionID == value.recoverySessionID,
                  reservationStoreRevision > 0,
                  reservation.expectedStoreRevision == reservationStoreRevision - 1 else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: value.operation,
                                               scope: value.resource.scope)
            }
        }
        return result
    }

    private static func validateRecoveryAdmission(
        _ references: RecoveryOwnerReferenceIndex,
        reservations: [RecoveryPhysicalResourceIdentity],
        operation: OperationIdentity,
        scope: Scope
    ) throws {
        if reservations.contains(where: { references.conflicts(with: $0, in: scope.installationID) }) {
            throw PrivateStoreFailure.make(.userRejected, operation: operation, scope: scope)
        }
    }

    private static func proposesCertificateMaterialAssociation(_ mutation: OwnerStoreMutation) -> Bool {
        guard case .upsert(.identityKeyBinding(let binding)) = mutation else { return false }
        return binding.certificateMaterialReference != nil
    }

    private static func isIdentityCertificateMaterialMutation(_ plan: OwnerMutationPlan) -> Bool {
        guard plan.owner == .identities, plan.mutations.count <= 2 else { return false }
        var binding: IdentityKeyBindingRecord?
        var lifecycle: IdentityLifecycleRecord?
        for mutation in plan.mutations {
            switch mutation {
            case .upsert(.identityKeyBinding(let value)):
                guard binding == nil, value.certificateMaterialReference != nil else { return false }
                binding = value
            case .upsert(.identityLifecycle(let value)):
                guard lifecycle == nil else { return false }
                lifecycle = value
            default:
                return false
            }
        }
        guard let binding,
              binding.identity.scope == plan.scope,
              binding.identity.generations == plan.generations,
              binding.keyReference.scope == plan.scope,
              binding.keyReference.generations == plan.generations else { return false }
        guard let lifecycle else { return true }
        if lifecycle.kind == .pkcs12Import {
            guard lifecycle.state == .terminalConfirmed, lifecycle.operation == plan.operation,
                  lifecycle.scope == plan.scope, lifecycle.generations == plan.generations,
                  lifecycle.commitBatchID == plan.id, lifecycle.terminalReceiptID == plan.id,
                  lifecycle.consentRequestID != nil, let staged = lifecycle.importBinding else { return false }
            return binding.identity.identityID.rawValue == staged.candidateID
                && binding.identity.signingKey == staged.signingKey
                && binding.keyReference == lifecycle.keyReference
                && binding.certificateMaterialReference == staged.certificateReference
        }
        return lifecycle.operation == plan.operation
            && lifecycle.identityID == binding.identity.identityID
            && lifecycle.scope == plan.scope
            && lifecycle.generations == plan.generations
            && lifecycle.keyReference == binding.keyReference
    }

    /// ENT-08 admits at most one identity for a public-key fingerprint in an exact vault
    /// owner scope. All generations and lifecycle states remain protected. This check and the
    /// store-revision write share the same transaction, including the optimistic store metadata
    /// fence for a competing writer. A caller cannot turn a matching historical row into a
    /// replacement by choosing a new identity ID or generation.
    private struct PortalAppIDValidatedTransition {
        let prior: PortalAppIDRecord?
        let previousGenerations: ContextGenerations?
    }

    /// The natural key, immutable UUID, row revision, lifecycle and evidence are checked in
    /// the same writer transaction as the CAS. Historical generations are read only to
    /// reconstruct the same logical resource after a fresh Portal observation.
    private static func validatePortalAppIDTransition(
        plan: OwnerMutationPlan, transition: PortalAppIDTransition, schema: StoreSchema,
        now: MonotonicInstant, in context: NSManagedObjectContext
    ) throws -> PortalAppIDValidatedTransition {
        func reject(_ code: FailureCode) -> Failure {
            PrivateStoreFailure.make(code, operation: plan.operation, scope: plan.scope)
        }
        guard plan.mutations.count == 1, case .upsert(.portalAppID(let proposed)) = plan.mutations[0],
              proposed.scope.scope == plan.scope, proposed.scope.generations == plan.generations,
              proposed.descriptor.key.kind == .appID,
              proposed.observedAt.timeIntervalSinceReferenceDate.isFinite else { throw reject(.invalidInput) }
        let key = proposed.descriptor.key
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "recordTypeCode == %d", PrivateOwnerRecordCodec.portalAppIDTypeCode)
        request.fetchLimit = Self.maximumConfigurationRows + 1
        request.fetchBatchSize = 128
        let rows = try context.fetch(request)
        guard rows.count <= Self.maximumConfigurationRows else { throw reject(.unavailable) }
        var prior: PortalAppIDRecord?
        var priorRevision: UInt64?
        var previousGenerations: ContextGenerations?
        var identities = Set<PortalAppIDRecordID>()
        for row in rows {
            guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.portal),
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let operation = try? PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData),
                  let scope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeData),
                  let generations = try? PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData),
                  let revision = parseRevision(row.value(forKey: "recordRevision")),
                  revision > 0, let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumEncodedRecordBytes,
                  let fingerprint = row.value(forKey: "keyFingerprint") as? String,
                  scope.installationID == plan.scope.installationID,
                  try PrivatePersistenceKey.encode(scope) == scopeData,
                  try PrivatePersistenceKey.encode(generations) == generationsData,
                  try PrivatePersistenceKey.encode(operation) == operationData else { throw reject(.integrityFailure) }
            let scopeRevision = try currentRevision(for: PrivatePersistenceKey.scope(scope, generations: generations),
                scopeBytes: scopeData, generationsBytes: generationsData, schema: schema, in: context)
            guard revision <= scopeRevision,
                  case .portalAppID(let existing) = try PrivateOwnerRecordCodec.decode(
                    typeCode: PrivateOwnerRecordCodec.portalAppIDTypeCode, version: version, payload: payload),
                  identities.insert(existing.descriptor.recordID).inserted,
                  fingerprint == (try PrivatePersistenceKey.record(.portalAppID(existing.descriptor.key))) else {
                throw reject(.integrityFailure)
            }
            try OwnerStoreRecord.portalAppID(existing).validate(owner: .portal, operation: operation,
                scope: scope, generations: generations)
            if existing.descriptor.key == key {
                guard scope == plan.scope, prior == nil else { throw reject(.conflictingIdentity) }
                prior = existing
                priorRevision = revision
                if generations != plan.generations { previousGenerations = generations }
            } else if existing.descriptor.recordID == proposed.descriptor.recordID {
                throw reject(.conflictingIdentity)
            }
        }
        if let prior, prior.descriptor.recordID != proposed.descriptor.recordID { throw reject(.conflictingIdentity) }

        func validateObservation(_ observation: PortalAppIDObservation) throws {
            guard observation.query.scope.scope == plan.scope,
                  observation.query.scope.generations == plan.generations,
                  observation.query.kind == .appID, observation.query.deadline == plan.deadline else {
                throw reject(.staleGeneration)
            }
            try observation.snapshot.validate(query: observation.query, session: observation.session, at: now)
            guard observation.snapshot.fetchedAt == proposed.observedAt, !proposed.tombstoned,
                  observation.snapshot.resources.contains(.appID(proposed.descriptor)) else { throw reject(.userRejected) }
            if let prior, prior.descriptor.registeredByEffectID != proposed.descriptor.registeredByEffectID {
                throw reject(.conflictingIdentity)
            }
            if prior == nil, let effect = proposed.descriptor.registeredByEffectID {
                try validatePortalJournalReferences(key: key, scope: plan.scope,
                    generations: plan.generations, registration: effect, in: context)
            }
        }

        switch transition {
        case .observe(let observation, let expected):
            guard expected == priorRevision, prior?.tombstoned != true else { throw reject(.staleGeneration) }
            try validateObservation(observation)
        case .restore(let observation, let expected):
            guard prior?.tombstoned == true, priorRevision == expected else { throw reject(.staleGeneration) }
            try validateObservation(observation)
        case .tombstone(let expected, let authorization):
            try authorization.session.validate(scope: proposed.scope, purpose: .portalRead, at: now)
            guard let prior, !prior.tombstoned, priorRevision == expected, previousGenerations == nil,
                  proposed.tombstoned, proposed.descriptor == prior.descriptor,
                  proposed.observedAt == prior.observedAt else { throw reject(.staleGeneration) }
            try validatePortalJournalReferences(key: key, scope: plan.scope, generations: plan.generations,
                registration: nil, in: context)
        }
        return PortalAppIDValidatedTransition(prior: prior, previousGenerations: previousGenerations)
    }

    /// Operation journal references pin a cache entry while work or an uncertain effect remains
    /// live. Completed historical operations retain evidence without pinning the cache.
    private static func validatePortalJournalReferences(
        key: PortalResourceKey, scope: Scope, generations: ContextGenerations, registration: EffectID?,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "recordTypeCode == %d AND ownerCode == %d",
            JournalRecordKind.operation.rawValue, Int16.min)
        request.fetchLimit = maximumConfigurationRows + 1
        request.fetchBatchSize = 128
        let rows = try context.fetch(request)
        guard rows.count <= maximumConfigurationRows else { throw PrivateStoreFailure.make(.unavailable, scope: scope) }
        var found = false
        for row in rows {
            guard let fingerprint = row.value(forKey: "keyFingerprint") as? String,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let rowScope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeData),
                  let rowGenerations = try? PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData),
                  rowScope.installationID == scope.installationID,
                  try PrivatePersistenceKey.encode(rowScope) == scopeData,
                  try PrivatePersistenceKey.encode(rowGenerations) == generationsData,
                  let stored = try fetchJournalRecord(key: fingerprint, kind: .operation,
                    as: JournalStoredOperation.self, context: context),
                  fingerprint == JournalStorageCodec.operationKey(scope.installationID, stored.operationID),
                  stored.scope == rowScope, stored.generations == rowGenerations else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
            guard snapshot.operationID == stored.operationID,
                  stored.lockKey == conflictKey(for: snapshot.plan),
                  try JournalStorageCodec.snapshot(snapshot) == stored.snapshot else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            try validateStoredOperation(stored, snapshot: snapshot, owner: OperationOwner.owner(for: snapshot.plan.kind),
                scope: rowScope, generations: rowGenerations)
            for effect in snapshot.effects where effect.intent.subjectIDs.contains(key.evidenceSubject) {
                if let registration {
                    if effect.intent.effectID == registration, effect.intent.kind == .portalMutation,
                       effect.intent.scope == scope, effect.intent.generations == generations,
                       effect.status == .observed, effect.certainty == .confirmed {
                        found = true
                    }
                } else if !snapshot.state.isTerminal || effect.isUnresolved {
                    throw PrivateStoreFailure.make(.conflictingIdentity, scope: scope)
                }
            }
        }
        if registration != nil && !found { throw PrivateStoreFailure.make(.userRejected, scope: scope) }
    }

    private static func validateProviderStateUniqueness(
        _ changes: [PrivateEncodedMutation], batch: OwnerMutationBatch, in context: NSManagedObjectContext
    ) throws {
        var incoming: [ProviderStateKey: ProviderStateID] = [:]
        var keyByID: [ProviderStateID: ProviderStateKey] = [:]
        for change in changes where change.key.owner == .anisette {
            guard case .upsert(let payload) = change.action else { continue }
            guard case .provider(let state) = try PrivateOwnerRecordCodec.decode(
                typeCode: payload.recordTypeCode, version: payload.version, payload: payload.data
            ), change.key == .provider(state.stateID) else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
            }
            let key = state.scope.stateKey
            guard incoming.updateValue(state.stateID, forKey: key) == nil else {
                throw PrivateStoreFailure.make(.duplicateIdentity, operation: batch.operation, scope: batch.scope)
            }
            keyByID[state.stateID] = key
        }
        guard !incoming.isEmpty else { return }

        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "ownerCode == %d", PrivatePersistenceKey.ownerCode(.anisette))
        request.fetchLimit = maximumConfigurationRows + 1
        request.fetchBatchSize = 128
        let rows = try context.fetch(request)
        guard rows.count <= maximumConfigurationRows else {
            throw PrivateStoreFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        for row in rows {
            guard let type = row.value(forKey: "recordTypeCode") as? Int16,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumEncodedRecordBytes,
                  case .provider(let state) = try PrivateOwnerRecordCodec.decode(typeCode: type, version: version, payload: payload),
                  row.value(forKey: "keyFingerprint") as? String == (try PrivatePersistenceKey.record(.provider(state.stateID))) else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
            }
            let key = state.scope.stateKey
            if let id = incoming[key], id != state.stateID {
                throw PrivateStoreFailure.make(.duplicateIdentity, operation: batch.operation, scope: batch.scope)
            }
            if let proposed = keyByID[state.stateID], proposed != key {
                throw PrivateStoreFailure.make(.conflictingIdentity, operation: batch.operation, scope: batch.scope)
            }
        }
    }

    private static func validateIdentityFingerprintUniqueness(
        _ encoded: PrivateEncodedBatch, batch: OwnerMutationBatch, scopeBytes: Data,
        schema: StoreSchema, in context: NSManagedObjectContext
    ) throws {
        var proposals: [IdentityReport] = []
        for mutation in encoded.mutations {
            guard case .identity = mutation.key, case .upsert(let payload) = mutation.action else { continue }
            let record = try PrivateOwnerRecordCodec.decode(
                typeCode: payload.recordTypeCode, version: payload.version, payload: payload.data
            )
            switch record {
            case .identity(let report): proposals.append(report)
            case .identityKeyBinding(let binding): proposals.append(binding.identity)
            default: break
            }
        }
        guard !proposals.isEmpty else { return }
        let isImport: Bool
        switch batch {
        case .transfer:
            isImport = true
        case .ownerChanges(let plan):
            isImport = plan.mutations.contains {
                guard case .upsert(.identityLifecycle(let lifecycle)) = $0 else { return false }
                return lifecycle.kind == .pkcs12Import && lifecycle.state == .terminalConfirmed
            }
        }
        func reject(_ code: FailureCode) -> Failure {
            PrivateStoreFailure.make(code, operation: batch.operation, scope: batch.scope)
        }
        func matches(_ lhs: IdentityReport, _ rhs: IdentityReport) -> Bool {
            lhs.signingKey.publicKeyFingerprint == rhs.signingKey.publicKeyFingerprint
                || lhs.signingKey.certificateID == rhs.signingKey.certificateID
        }
        for (index, proposal) in proposals.enumerated() {
            guard proposal.scope == batch.scope, proposal.generations == batch.generations else {
                throw reject(.staleGeneration)
            }
            if proposals.prefix(index).contains(where: { matches($0, proposal) }) {
                throw reject(.conflictingIdentity)
            }
        }
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(
            format: "ownerCode == %d AND scopeData == %@ AND (recordTypeCode == %d OR recordTypeCode == %d)",
            PrivatePersistenceKey.ownerCode(.identities), scopeBytes as NSData,
            PrivateOwnerRecordCodec.identityRecordTypeCode, PrivateOwnerRecordCodec.identityKeyBindingTypeCode
        )
        request.fetchLimit = Self.maximumConfigurationRows + 1
        let rows = try context.fetch(request)
        guard rows.count <= Self.maximumConfigurationRows else { throw reject(.unavailable) }
        var duplicate = false
        var conflicting = false
        var revisions: [ContextGenerations: UInt64] = [:]
        for row in rows {
            guard let generationsData = row.value(forKey: "generationsData") as? Data,
                  let rowGenerations = try? PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData),
                  (try? PrivatePersistenceKey.encode(rowGenerations)) == generationsData,
                  let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data, payload.count <= Self.maximumEncodedRecordBytes,
                  let revisionText = row.value(forKey: "recordRevision") as? String,
                  let rowRevision = UInt64(revisionText), rowRevision > 0,
                  let operationData = row.value(forKey: "operationData") as? Data,
                  let rowOperation = try? PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData),
                  (try? PrivatePersistenceKey.encode(rowOperation)) == operationData,
                  let keyFingerprint = row.value(forKey: "keyFingerprint") as? String else {
                throw reject(.integrityFailure)
            }
            let scopeRevision: UInt64
            if let cached = revisions[rowGenerations] {
                scopeRevision = cached
            } else {
                scopeRevision = try Self.currentRevision(
                    for: PrivatePersistenceKey.scope(batch.scope, generations: rowGenerations),
                    scopeBytes: scopeBytes, generationsBytes: generationsData, schema: schema, in: context
                )
                revisions[rowGenerations] = scopeRevision
            }
            guard rowRevision <= scopeRevision else { throw reject(.integrityFailure) }
            let record = try PrivateOwnerRecordCodec.decode(typeCode: typeCode, version: version, payload: payload)
            try PrivateOwnerRecordCodec.validateRecordRevision(record, recordRevision: rowRevision, scope: batch.scope)
            try record.validate(owner: .identities, operation: rowOperation, scope: batch.scope, generations: rowGenerations)
            guard keyFingerprint == (try PrivatePersistenceKey.record(record.key)) else { throw reject(.integrityFailure) }
            let existing: IdentityReport
            let hasKeyBinding: Bool
            switch record {
            case .identity(let report):
                existing = report
                hasKeyBinding = false
            case .identityKeyBinding(let binding):
                existing = binding.identity
                hasKeyBinding = true
            default:
                throw reject(.integrityFailure)
            }
            for proposal in proposals where matches(existing, proposal) {
                // Ordinary updates may retain their own identity. Import never overwrites it.
                if existing.identityID == proposal.identityID && !isImport { continue }
                if hasKeyBinding && existing.signingKey.publicKeyFingerprint == proposal.signingKey.publicKeyFingerprint
                    && existing.signingKey.certificateID == proposal.signingKey.certificateID {
                    duplicate = true
                } else {
                    conflicting = true
                }
            }
        }
        if conflicting { throw reject(.conflictingIdentity) }
        if duplicate { throw reject(.duplicateIdentity) }
    }

    /// A staged key cannot enter an identity through the ordinary owner writer, even if the
    /// caller omits its certificate reference or supplies a different operation. Check the
    /// durable staging records in the same writer transaction as the proposed publication.
    private static func validateStagedImportPublication(
        _ binding: IdentityKeyBindingRecord, plan: OwnerMutationPlan, admitted: Bool,
        scopeBytes: Data, generationsBytes: Data, revision: UInt64, schema: StoreSchema,
        in context: NSManagedObjectContext
    ) throws {
        let resources = [binding.keyReference, binding.certificateMaterialReference].compactMap { $0 }
            .compactMap(RecoveryPhysicalResourceIdentity.from)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "ownerCode == %d AND recordTypeCode == %d AND scopeData == %@",
            PrivatePersistenceKey.ownerCode(.identities), PrivateOwnerRecordCodec.identityLifecycleTypeCode, scopeBytes as NSData)
        request.fetchLimit = Self.maximumConfigurationRows + 1
        let rows = try context.fetch(request)
        guard rows.count <= Self.maximumConfigurationRows else {
            throw PrivateStoreFailure.make(.unavailable, operation: plan.operation, scope: plan.scope)
        }
        for row in rows {
            guard let code = row.value(forKey: "recordTypeCode") as? Int16,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data,
                  payload.count <= Self.maximumEncodedRecordBytes,
                  case .identityLifecycle(let record) = try PrivateOwnerRecordCodec.decode(
                      typeCode: code, version: version, payload: payload) else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: plan.operation, scope: plan.scope)
            }
            let stagedResources = [record.keyReference, record.importBinding?.certificateReference]
                .compactMap { $0 }.compactMap(RecoveryPhysicalResourceIdentity.from)
            guard record.kind == .pkcs12Import,
                  resources.contains(where: { stagedResources.contains($0) }) else { continue }
            guard admitted, Self.isIdentityCertificateMaterialMutation(plan), record.operation == plan.operation,
                  record.state == .consentConsumed, let staged = record.importBinding,
                  record.transitionSequence < UInt64.max,
                  record.keyReference == binding.keyReference,
                  staged.certificateReference == binding.certificateMaterialReference,
                  staged.candidateID == binding.identity.identityID.rawValue,
                  staged.signingKey == binding.identity.signingKey,
                  plan.mutations.contains(where: {
                      guard case .upsert(.identityLifecycle(let terminal)) = $0 else { return false }
                      return terminal.kind == .pkcs12Import && terminal.state == .terminalConfirmed
                          && terminal.importBinding == staged && terminal.keyReference == record.keyReference
                          && terminal.consentRequestID == record.consentRequestID
                          && terminal.transitionSequence == record.transitionSequence + 1
                  }) else {
                throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
            }
            // Validate the persisted row through the ordinary record reader as well.
            guard case .identityLifecycle(let current)? = try Self.readValidatedRecord(
                key: .identityLifecycle(record.operation), owner: .identities, scopeBytes: scopeBytes,
                generationsBytes: generationsBytes, expectedScopeRevision: revision, schema: schema, in: context
            ), current == record else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: plan.operation, scope: plan.scope)
            }
        }
    }

    /// Check the source records as well as the exact bindings. Older rows can predate the
    /// binding index, and opaque handles cannot prove that a file is independent.
    private static func validateUnreferencedReservation(
        _ identity: RecoveryPhysicalResourceIdentity,
        operation: OperationIdentity,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "ownerCode != %d", Int16.min)
        request.fetchLimit = 100_001
        request.fetchBatchSize = 128
        let rows = try context.fetch(request)
        guard rows.count <= 100_000 else {
            throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: identity.scope)
        }
        for row in rows {
            guard let ownerCode = row.value(forKey: "ownerCode") as? Int16,
                  let kind = row.value(forKey: "recordTypeCode") as? Int16,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let scope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeData),
                  scope.installationID == identity.installationID else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: identity.scope)
            }
            let record = try PrivateOwnerRecordCodec.decode(typeCode: kind, version: version, payload: payload)
            guard Self.owner(forPersistenceCode: ownerCode) == record.owner else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: identity.scope)
            }
            if record.recoveryReferenceIndex.conflicts(with: identity, in: scope.installationID) {
                throw PrivateStoreFailure.make(.userRejected, operation: operation, scope: identity.scope)
            }
        }
    }

    private static func writeRecoveryBinding(
        _ payload: RecoveryBindingPayload,
        key: String,
        sourceScope: Scope,
        sourceGenerations: ContextGenerations,
        operation: OperationIdentity,
        revision: UInt64,
        in context: NSManagedObjectContext
    ) throws {
        try payload.validate(scope: sourceScope, generations: sourceGenerations)
        let bytes = try RecoveryRecordCodec.encode(payload, kind: .binding, key: key)
        guard bytes.count <= RecoveryRecordCodec.maximumBytes else {
            throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: sourceScope)
        }
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: sourceScope) }
        let row: NSManagedObject
        if let existing = rows.first {
            guard existing.value(forKey: "ownerCode") as? Int16 == Int16.min,
                  existing.value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.binding.rawValue else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: sourceScope)
            }
            row = existing
        } else {
            row = NSManagedObject(entity: try entity(named: "OwnerRecord", in: context), insertInto: context)
        }
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(RecoveryRecordKind.binding.rawValue, forKey: "recordTypeCode")
        row.setValue(try PrivatePersistenceKey.encode(sourceScope), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(sourceGenerations), forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(operation), forKey: "operationData")
        row.setValue(String(revision), forKey: "recordRevision")
        row.setValue(Int64(1), forKey: "codecVersion")
        row.setValue(bytes, forKey: "payload")
    }

    /// Reconciles an owner's durable physical bindings in the same Core Data transaction as
    /// its owner-record mutation. Removed references lose their binding atomically; unknown or
    /// malformed existing rows abort the owner commit instead of being silently discarded.
    private static func replaceRecoveryBindings(
        for sourceRecordDigest: String,
        holder: StoreOwner,
        identities: [RecoveryPhysicalResourceIdentity],
        sourceScope: Scope,
        sourceGenerations: ContextGenerations,
        operation: OperationIdentity,
        revision: UInt64,
        keepSuperseded: Bool = false,
        providerFiles: [ProtectedFileReference] = [],
        in context: NSManagedObjectContext
    ) throws {
        let wanted = Set(identities.map(\.stableIdentity))
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 100_001
        request.predicate = NSPredicate(format: "recordTypeCode == %d", RecoveryRecordKind.binding.rawValue)
        request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
        let rows = try context.fetch(request)
        guard rows.count <= 100_000 else {
            throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: sourceScope)
        }
        var keys = Set<String>()
        for row in rows {
            guard let key = row.value(forKey: "keyFingerprint") as? String,
                  keys.insert(key).inserted,
                  let scopeData = row.value(forKey: "scopeData") as? Data,
                  let generationsData = row.value(forKey: "generationsData") as? Data,
                  let bytes = row.value(forKey: "payload") as? Data,
                  let rawKind = row.value(forKey: "recordTypeCode") as? Int16,
                  let kind = RecoveryRecordKind(rawValue: rawKind), kind == .binding else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: sourceScope)
            }
            let rowScope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
            let rowGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
            guard try PrivatePersistenceKey.encode(rowScope) == scopeData,
                  try PrivatePersistenceKey.encode(rowGenerations) == generationsData else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: sourceScope)
            }
            let binding = try RecoveryRecordCodec.decode(RecoveryBindingPayload.self, from: bytes, kind: kind, key: key)
            try binding.validate(scope: rowScope, generations: rowGenerations)
            guard key == RecoveryRecordCodec.key(
                kind: kind,
                identity: "\(binding.sourceRecordDigest):\(binding.identity.stableIdentity)"
            ) else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: sourceScope)
            }
            if !keepSuperseded, binding.sourceRecordDigest == sourceRecordDigest,
               binding.holder == holder,
               rowScope == sourceScope,
               rowGenerations == sourceGenerations,
               !wanted.contains(binding.identity.stableIdentity) {
                context.delete(row)
            }
        }

        let filesByID = Dictionary(uniqueKeysWithValues: providerFiles.map { ($0.id, $0) })
        for identity in identities.sorted(by: { $0.stableIdentity < $1.stableIdentity }) {
            let binding = RecoveryBindingPayload(
                identity: identity,
                holder: holder,
                sourceRecordDigest: sourceRecordDigest,
                sourceRevision: revision,
                operation: operation,
                providerFile: identity.storage == .files ? filesByID[identity.resourceID] : nil
            )
            let bindingKey = RecoveryRecordCodec.key(
                kind: .binding,
                identity: "\(sourceRecordDigest):\(identity.stableIdentity)"
            )
            try writeRecoveryBinding(
                binding,
                key: bindingKey,
                sourceScope: sourceScope,
                sourceGenerations: sourceGenerations,
                operation: operation,
                revision: revision,
                in: context
            )
        }
    }

    /// Installation-wide V2 revision used by recovery CAS. The exact store writer instance and
    /// migration lock remain private to Infrastructure.
    func recoveryStoreRevision(schema: StoreSchema) async throws -> StoreRevision {
        guard Self.supportsRecoveryProtocol(schema.version),
              case .ready = readiness,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              let context = writerContext else { throw PrivateStoreFailure.make(.unavailable, phase: .acquiring) }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let value = try await context.perform {
                context.refreshAllObjects()
                return try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
            }
            await PrivateStoreProcessGate.shared.release()
            return try StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
                                     scope: Scope(installationID: installationID),
                                     generations: ContextGenerations(), value: value)
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Reads only the separate classification record. Original journal and outbox rows are
    /// never rewritten by this API.
    func readHistoricalClassification(
        _ subject: HistoricalRecordSubject,
        schema: StoreSchema
    ) async throws -> HistoricalClassificationRecord? {
        guard Self.supportsRecoveryProtocol(schema.version),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version, let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let result: HistoricalClassificationRecord? = try await context.perform {
                context.refreshAllObjects()
                let storeRevision = try Self.storeMetadataRevision(
                    schema: schema, installationID: installationID, in: context
                )
                return try Self.loadHistoricalClassification(
                    subject, installationID: installationID, maximumStoreRevision: storeRevision, in: context
                )?.record
            }
            await PrivateStoreProcessGate.shared.release()
            return result
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Derives a historical relationship from the exact immutable source row and its existing
    /// PST-0012/PST-0015 metadata, then commits only a versioned metadata row under the same
    /// installation revision CAS. The source row, replay cursors, holds and reservations remain
    /// untouched.
    func persistHistoricalClassification(
        _ request: HistoricalClassificationRequest,
        schema: StoreSchema
    ) async throws -> HistoricalClassificationReceipt {
        let operation = OperationIdentity(
            operationID: request.subject.operationID,
            attemptID: AttemptID(rawValue: request.attemptID)
        )
        let installationScope = try Scope(installationID: self.installationID)
        guard Self.supportsRecoveryProtocol(schema.version),
              request.expectedStoreRevision.schemaID == schema.id,
              request.expectedStoreRevision.schemaVersion == schema.version,
              request.expectedStoreRevision.scope == installationScope,
              request.expectedStoreRevision.generations == ContextGenerations(),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld else {
            throw PrivateStoreFailure.make(.unavailable, operation: operation,
                                           scope: request.expectedStoreRevision.scope)
        }
        guard !Task.isCancelled else {
            throw PrivateStoreFailure.make(.cancelled, operation: operation,
                                           scope: request.expectedStoreRevision.scope)
        }
        do {
            try applyFileProtectionIfPresent(phase: .beforeCommit)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw PrivateStoreFailure.make(.persistenceFailure, operation: operation,
                                           scope: request.expectedStoreRevision.scope)
        }

        await PrivateStoreProcessGate.shared.acquireAdmissionBarrier()
        var gateHeld = true
        do {
            try await PrivateStoreProcessGate.shared.requireReservationState(
                for: installationID, authority: storeAuthority
            )
            let fault = armedFault
            if [.diskFullBeforeSave, .saveFailedBeforeCommit, .unknownAfterSave, .failAfterFirstMutation].contains(fault) {
                armedFault = .none
            }
            if fault == .diskFullBeforeSave {
                await PrivateStoreProcessGate.shared.release()
                gateHeld = false
                throw PrivateStoreFailure.make(.persistenceFailure, operation: operation,
                                               scope: request.expectedStoreRevision.scope)
            }

            let transactionInstallationID = self.installationID
            let outcome = await context.perform { () -> HistoricalClassificationTransactionOutcome in
                do {
                    context.refreshAllObjects()
                    let currentRevision = try Self.storeMetadataRevision(
                        schema: schema, installationID: transactionInstallationID, in: context
                    )
                    let raw = try Self.rawHistoricalSource(
                        request.subject, installationID: transactionInstallationID, in: context
                    )
                    guard let raw else {
                        return .classificationFailure(.missingOriginalRecord)
                    }
                    if let existing = try Self.loadHistoricalClassification(
                        request.subject, installationID: transactionInstallationID,
                        maximumStoreRevision: currentRevision, in: context
                    ) {
                        let (expectedAppliedRevision, expectedRevisionOverflow) =
                            request.expectedStoreRevision.value.addingReportingOverflow(1)
                        guard existing.record.classificationAttemptID == request.attemptID,
                              existing.record.sourceDigest == raw.sourceDigest,
                              !expectedRevisionOverflow,
                              existing.record.appliedStoreRevision == expectedAppliedRevision else {
                            return .failed(PrivateStoreFailure.make(
                                .userRejected, operation: existing.record.sourceOperation,
                                scope: existing.record.scope
                            ))
                        }
                        return .committed(HistoricalClassificationReceipt(
                            record: existing.record, alreadyCommitted: true
                        ))
                    }
                    guard currentRevision == request.expectedStoreRevision.value else {
                        return .failed(PrivateStoreFailure.make(
                            .staleGeneration, operation: operation,
                            scope: request.expectedStoreRevision.scope
                        ))
                    }
                    let draft = try Self.makeHistoricalClassificationDraft(
                        request: request, source: raw, installationID: transactionInstallationID,
                        maximumStoreRevision: currentRevision, schema: schema, context: context
                    )
                    let (nextRevision, overflow) = currentRevision.addingReportingOverflow(1)
                    guard !overflow else {
                        return .failed(PrivateStoreFailure.make(
                            .invariantViolation, operation: draft.sourceOperation, scope: draft.scope
                        ))
                    }
                    let record = try draft.record(appliedStoreRevision: nextRevision)
                    try record.validate(
                        expectedOperation: draft.sourceOperation, expectedScope: draft.scope,
                        rowRevision: draft.originalRecordRevision, maximumStoreRevision: nextRevision
                    )
                    let key = RecoveryRecordCodec.key(
                        kind: .historicalClassification,
                        identity: "\(transactionInstallationID.rawValue.uuidString.lowercased()):\(request.subject.stableIdentity)"
                    )
                    try Self.writeJournalRecoveryRecord(
                        record, kind: .historicalClassification, key: key,
                        scope: draft.scope, generations: draft.generations,
                        operation: draft.sourceOperation, revision: nextRevision, context: context
                    )
                    if fault == .failAfterFirstMutation {
                        throw PrivateStoreFailure.make(
                            .persistenceFailure, operation: draft.sourceOperation, scope: draft.scope
                        )
                    }
                    try Self.incrementStoreRevision(schema: schema, installationID: transactionInstallationID, in: context)
                    guard try Self.storeMetadataRevision(schema: schema, installationID: transactionInstallationID, in: context)
                            == nextRevision else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: draft.sourceOperation, scope: draft.scope)
                    }
                    guard !Task.isCancelled else {
                        throw PrivateStoreFailure.make(.cancelled, operation: draft.sourceOperation, scope: draft.scope)
                    }
                    if fault == .saveFailedBeforeCommit {
                        throw PrivateStoreFailure.make(
                            .persistenceFailure, operation: draft.sourceOperation, scope: draft.scope
                        )
                    }
                    try context.save()
                    if fault == .unknownAfterSave {
                        return .failed(PrivateStoreFailure.make(
                            .unknownOutcome, operation: draft.sourceOperation, scope: draft.scope,
                            certainty: .unknown, phase: .committing
                        ))
                    }
                    return .committed(HistoricalClassificationReceipt(record: record, alreadyCommitted: false))
                } catch let failure as HistoricalClassificationFailure {
                    context.rollback()
                    context.refreshAllObjects()
                    return .classificationFailure(failure)
                } catch let failure as Failure {
                    context.rollback()
                    context.refreshAllObjects()
                    return .failed(failure)
                } catch {
                    context.rollback()
                    context.refreshAllObjects()
                    return .failed(PrivateStoreFailure.make(
                        .persistenceFailure, operation: operation,
                        scope: request.expectedStoreRevision.scope
                    ))
                }
            }
            await PrivateStoreProcessGate.shared.release()
            gateHeld = false
            switch outcome {
            case .failed(let failure): throw failure
            case .classificationFailure(let failure): throw failure
            case .committed(let receipt):
                do {
                    try applyFileProtectionIfPresent(phase: .afterCommit)
                    return receipt
                } catch {
                    throw PrivateStoreFailure.make(
                        .unknownOutcome, operation: receipt.record.sourceOperation,
                        scope: receipt.record.scope, certainty: .unknown, phase: .committing
                    )
                }
            }
        } catch {
            if gateHeld {
                await PrivateStoreProcessGate.shared.release()
                gateHeld = false
            }
            throw error
        }
    }

    /// Reads the durable P18 receipt without making a dispatch decision. The caller must pass
    /// the complete identity again; a row keyed by the same attempt but a different resource is
    /// an integrity failure, not a receipt for that request.
    func readCleanupDispatchRecord(
        _ identity: ResourceCleanupIdentity,
        schema: StoreSchema
    ) async throws -> (record: ResourceCleanupDispatchRecord, storeRevision: StoreRevision)? {
        guard Self.supportsCleanupProtocol(schema.version),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version, let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, operation: identity.operation,
                                           scope: identity.resource.key.partition.scope, phase: .acquiring)
        }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let result: (ResourceCleanupDispatchRecord, StoreRevision)? = try await context.perform { () throws -> (ResourceCleanupDispatchRecord, StoreRevision)? in
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                _ = try Self.readRecoveryRows(
                    schema: schema, installationID: installationID, revision: revision, in: context
                )
                guard let record = try Self.loadCleanupDispatchRecord(
                    identity, installationID: installationID, maximumStoreRevision: revision, in: context
                ) else { return nil }
                let storeRevision = try StoreRevision(
                    schemaID: schema.id, schemaVersion: schema.version,
                    scope: Scope(installationID: installationID), generations: ContextGenerations(), value: revision
                )
                return (record, storeRevision)
            }
            await PrivateStoreProcessGate.shared.release()
            return result
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// Invokes one backend only while the exact durable executing receipt and its reservation
    /// are still current. The Core Data row and reservation are rechecked after reserved
    /// admission has fenced cooperating writers and before the backend closure is entered.
    /// A backend error is always reported as uncertain because the external operation may have
    /// crossed its effect boundary before returning the error.
    func invokeReservedCleanup<Result: Sendable>(
        _ identity: ResourceCleanupIdentity,
        executing expectedRecord: ResourceCleanupDispatchRecord,
        schema: StoreSchema,
        _ backend: @Sendable (PrivateStoreResourceAdmission) async throws -> Result
    ) async -> PrivateStoreCleanupInvocationResult<Result> {
        let scope = identity.resource.key.partition.scope
        let physical: RecoveryPhysicalResourceIdentity
        do {
            physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
        } catch {
            return .denied(PrivateStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope))
        }
        guard let installationScope = try? Scope(installationID: installationID) else {
            return .denied(PrivateStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope))
        }
        guard Self.supportsCleanupProtocol(schema.version),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld,
              expectedRecord.phase == .executing,
              expectedRecord.executionStoreRevision == expectedRecord.appliedStoreRevision,
              (try? expectedRecord.validate(
                  scope: installationScope,
                  generations: ContextGenerations(),
                  rowRevision: expectedRecord.appliedStoreRevision,
                  maximumStoreRevision: expectedRecord.appliedStoreRevision
              )) == physical else {
            return .denied(PrivateStoreFailure.make(.unavailable, operation: identity.operation, scope: scope,
                                                    phase: .acquiring))
        }

        let result: PrivateStoreCleanupInvocationResult<Result>
        let transactionInstallationID = installationID
        do {
            result = try await PrivateStoreProcessGate.shared.withReservedCleanupAdmission(
                scope: scope, identity: physical, operation: identity.operation, authority: storeAuthority
            ) { admission in
                try admission.validate(physical, scope: scope, storage: physical.storage)
                try await context.perform {
                    context.refreshAllObjects()
                    let currentRevision = try Self.storeMetadataRevision(
                        schema: schema, installationID: transactionInstallationID, in: context
                    )
                    guard currentRevision == expectedRecord.appliedStoreRevision else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope,
                                                        phase: .acquiring)
                    }
                    let recovery = try Self.readRecoveryRows(
                        schema: schema, installationID: transactionInstallationID,
                        revision: currentRevision, in: context
                    )
                    guard let current = try Self.loadCleanupDispatchRecord(
                        identity, installationID: transactionInstallationID,
                        maximumStoreRevision: currentRevision, in: context
                    ), current == expectedRecord,
                          let reservationID = current.reservationID,
                          let reservation = recovery.reservations[reservationID],
                          reservation.id == identity.operation.attemptID.rawValue,
                          reservation.operation == identity.operation,
                          reservation.identity == physical,
                          reservation.recoverySessionID == current.recoverySessionID,
                          let reservationRevision = current.reservationStoreRevision,
                          reservation.expectedStoreRevision < UInt64.max,
                          reservation.expectedStoreRevision + 1 == reservationRevision else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope,
                                                        phase: .acquiring)
                    }
                }
                guard !Task.isCancelled else {
                    throw PrivateStoreFailure.make(.cancelled, operation: identity.operation, scope: scope,
                                                   certainty: .cancelled, phase: .acquiring)
                }
                do {
                    return .observed(try await backend(admission))
                } catch {
                    return .uncertain(PrivateStoreFailure.make(
                        .unknownOutcome, operation: identity.operation, scope: scope,
                        certainty: .unknown, phase: .observing
                    ))
                }
            }
        } catch let failure as Failure {
            result = .denied(failure)
        } catch {
            result = .denied(PrivateStoreFailure.make(.unavailable, operation: identity.operation,
                                                      scope: scope, phase: .acquiring))
        }
        return result
    }

    /// Rechecks a persisted reconciliation-required reservation and performs only a read-only
    /// backend observation. Unlike dispatch admission, unrelated installation writes may have
    /// advanced the global revision; the exact receipt row and reservation remain the CAS identity.
    func observeReservedCleanup<Result: Sendable>(
        _ identity: ResourceCleanupIdentity,
        reconciliation expectedRecord: ResourceCleanupDispatchRecord,
        schema: StoreSchema,
        _ backend: @Sendable (PrivateStoreResourceAdmission) async throws -> Result
    ) async -> PrivateStoreCleanupInvocationResult<Result> {
        let scope = identity.resource.key.partition.scope
        let physical: RecoveryPhysicalResourceIdentity
        do {
            physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
        } catch {
            return .denied(PrivateStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope))
        }
        guard let installationScope = try? Scope(installationID: installationID),
              Self.supportsCleanupProtocol(schema.version),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld,
              expectedRecord.phase == .reconciliationRequired,
              (try? expectedRecord.validate(
                  scope: installationScope,
                  generations: ContextGenerations(),
                  rowRevision: expectedRecord.appliedStoreRevision,
                  maximumStoreRevision: expectedRecord.appliedStoreRevision
              )) == physical else {
            return .denied(PrivateStoreFailure.make(.unavailable, operation: identity.operation, scope: scope,
                                                    phase: .acquiring))
        }

        let transactionInstallationID = installationID
        do {
            return try await PrivateStoreProcessGate.shared.withReservedCleanupAdmission(
                scope: scope, identity: physical, operation: identity.operation, authority: storeAuthority
            ) { admission in
                try admission.validate(physical, scope: scope, storage: physical.storage)
                try await context.perform {
                    context.refreshAllObjects()
                    let currentRevision = try Self.storeMetadataRevision(
                        schema: schema, installationID: transactionInstallationID, in: context
                    )
                    guard currentRevision >= expectedRecord.appliedStoreRevision else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: identity.operation,
                                                        scope: scope, phase: .acquiring)
                    }
                    let recovery = try Self.readRecoveryRows(
                        schema: schema, installationID: transactionInstallationID,
                        revision: currentRevision, in: context
                    )
                    guard let current = try Self.loadCleanupDispatchRecord(
                        identity, installationID: transactionInstallationID,
                        maximumStoreRevision: currentRevision, in: context
                    ), current == expectedRecord,
                          let reservationID = current.reservationID,
                          let reservation = recovery.reservations[reservationID],
                          reservation.id == identity.operation.attemptID.rawValue,
                          reservation.operation == identity.operation,
                          reservation.identity == physical,
                          reservation.recoverySessionID == current.recoverySessionID else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: identity.operation,
                                                        scope: scope, phase: .acquiring)
                    }
                }
                guard !Task.isCancelled else {
                    throw PrivateStoreFailure.make(.cancelled, operation: identity.operation, scope: scope,
                                                   certainty: .cancelled, phase: .acquiring)
                }
                do {
                    return .observed(try await backend(admission))
                } catch {
                    return .uncertain(PrivateStoreFailure.make(
                        .unknownOutcome, operation: identity.operation, scope: scope,
                        certainty: .unknown, phase: .observing
                    ))
                }
            }
        } catch let failure as Failure {
            return .denied(failure)
        } catch {
            return .denied(PrivateStoreFailure.make(.unavailable, operation: identity.operation,
                                                    scope: scope, phase: .acquiring))
        }
    }

    /// Atomically advances one exact P18 cleanup receipt and, when entering pending, creates
    /// its physical reservation in the same Core Data save. Terminal transitions release only
    /// that receipt's reservation in the same save. Every effect transition is CAS-bound to the
    /// immediately preceding durable store revision.
    func transitionCleanupDispatch(
        _ request: ResourceCleanupStoreRequest,
        schema: StoreSchema
    ) async throws -> ResourceCleanupDispatchRecord {
        let identity = request.identity
        let operation = identity.operation
        let targetScope = identity.resource.key.partition.scope
        let installationScope = try Scope(installationID: installationID)
        guard Self.supportsCleanupProtocol(schema.version),
              request.expectedStoreRevision.schemaID == schema.id,
              request.expectedStoreRevision.schemaVersion == schema.version,
              request.expectedStoreRevision.scope == installationScope,
              request.expectedStoreRevision.generations == ContextGenerations(),
              request.recoverySessionID != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld else {
            throw PrivateStoreFailure.make(.unavailable, operation: operation,
                                           scope: targetScope, phase: .acquiring)
        }
        guard !Task.isCancelled else {
            throw PrivateStoreFailure.make(.cancelled, operation: operation,
                                           scope: targetScope, certainty: .cancelled, phase: .acquiring)
        }
        do {
            try applyFileProtectionIfPresent(phase: .beforeCommit)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw PrivateStoreFailure.make(.persistenceFailure, operation: operation, scope: targetScope)
        }

        let gate = PrivateStoreProcessGate.shared
        await gate.acquireAdmissionBarrier()
        var gateHeld = true
        do {
            try await gate.requireReservationState(for: installationID, authority: storeAuthority)
            let fault = armedFault
            if [.diskFullBeforeSave, .saveFailedBeforeCommit, .unknownAfterSave, .failAfterFirstMutation].contains(fault) {
                armedFault = .none
            }
            if fault == .diskFullBeforeSave {
                await gate.release()
                gateHeld = false
                throw PrivateStoreFailure.make(.persistenceFailure, operation: operation, scope: targetScope)
            }

            let transactionInstallationID = self.installationID
            let outcome = await context.perform { () -> CleanupDispatchTransactionOutcome in
                var saveAttempted = false
                do {
                    context.refreshAllObjects()
                    let currentRevision = try Self.storeMetadataRevision(
                        schema: schema, installationID: transactionInstallationID, in: context
                    )
                    let recovery = try Self.readRecoveryRows(
                        schema: schema, installationID: transactionInstallationID,
                        revision: currentRevision, in: context
                    )
                    let existing = try Self.loadCleanupDispatchRecord(
                        identity, installationID: transactionInstallationID,
                        maximumStoreRevision: currentRevision, in: context
                    )
                    if let existing,
                       Self.isExactCleanupRetry(existing, request: request) {
                        return .committed(existing, recovery.identities)
                    }
                    if existing == nil, case .propose = request.mutation,
                       (recovery.cleanupOperationIDs.contains(operation.operationID.rawValue)
                        || recovery.cleanupAttemptIDs.contains(operation.attemptID.rawValue)
                        || recovery.cleanupRequestIDs.contains(identity.requestID.rawValue)) {
                        return .failed(PrivateStoreFailure.make(.userRejected, operation: operation, scope: targetScope))
                    }
                    if case .authorize(_, _, _, let approvalID, _, _) = request.mutation,
                       recovery.cleanupApprovalIDs.contains(approvalID) {
                        return .failed(PrivateStoreFailure.make(.userRejected, operation: operation, scope: targetScope))
                    }
                    // The request CAS is against the live installation revision. The row's
                    // appliedStoreRevision is historical and may be older after unrelated
                    // commits; the row was just loaded and validated in this same transaction,
                    // so its current phase and exact operation identity remain the row-level CAS.
                    guard currentRevision == request.expectedStoreRevision.value else {
                        return .failed(PrivateStoreFailure.make(
                            .staleGeneration, operation: operation, scope: targetScope
                        ))
                    }
                    guard currentRevision < UInt64.max else {
                        return .failed(PrivateStoreFailure.make(
                            .invariantViolation, operation: operation, scope: targetScope
                        ))
                    }
                    let nextRevision = currentRevision + 1
                    let next = try Self.makeCleanupDispatchSuccessor(
                        existing, request: request, nextStoreRevision: nextRevision
                    )
                    _ = try next.validate(
                        scope: installationScope, generations: ContextGenerations(),
                        rowRevision: nextRevision, maximumStoreRevision: nextRevision
                    )
                    let recordKey = Self.cleanupDispatchKey(
                        installationID: transactionInstallationID, identity: identity
                    )
                    var nextFences = recovery.identities
                    switch request.mutation {
                    case .reserve:
                        let physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
                        guard !recovery.reservationIDs.contains(identity.operation.attemptID.rawValue),
                              !recovery.identities.contains(where: { $0.conflicts(with: physical) }),
                              !recovery.bindings.contains(where: { $0.conflicts(with: physical) }) else {
                            return .failed(PrivateStoreFailure.make(.userRejected, operation: operation, scope: targetScope))
                        }
                        try Self.validateUnreferencedReservation(physical, operation: operation, in: context)
                        let reservation = RecoveryReservationPayload(
                            id: identity.operation.attemptID.rawValue,
                            identity: physical,
                            operation: identity.operation,
                            expectedStoreRevision: currentRevision,
                            recoverySessionID: request.recoverySessionID
                        )
                        try Self.writeCleanupReservation(
                            reservation, revision: nextRevision, context: context
                        )
                        nextFences.append(physical)
                    default:
                        if let prior = existing, prior.phase.requiresReservation,
                           next.phase.isTerminal {
                            guard let reservationID = prior.reservationID,
                                  let reservation = recovery.reservations[reservationID],
                                  reservation.operation == operation,
                                  reservation.identity == (try RecoveryPhysicalResourceIdentity.from(identity.resource)) else {
                                return .failed(PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: targetScope))
                            }
                            try Self.deleteCleanupReservation(reservation, context: context)
                            nextFences.removeAll { $0 == reservation.identity }
                        }
                    }
                    try Self.writeJournalRecoveryRecord(
                        next, kind: .cleanupDispatch, key: recordKey,
                        scope: installationScope, generations: ContextGenerations(),
                        operation: operation, revision: nextRevision, context: context
                    )
                    if fault == .failAfterFirstMutation {
                        throw PrivateStoreFailure.make(.persistenceFailure, operation: operation, scope: targetScope)
                    }
                    try Self.incrementStoreRevision(schema: schema, installationID: transactionInstallationID, in: context)
                    guard try Self.storeMetadataRevision(schema: schema, installationID: transactionInstallationID, in: context)
                            == nextRevision else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: targetScope)
                    }
                    guard !Task.isCancelled else {
                        throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: targetScope,
                                                       certainty: .cancelled)
                    }
                    if fault == .saveFailedBeforeCommit {
                        throw PrivateStoreFailure.make(.persistenceFailure, operation: operation, scope: targetScope)
                    }
                    saveAttempted = true
                    try context.save()
                    if fault == .unknownAfterSave {
                        return .unknown(PrivateStoreFailure.make(
                            .unknownOutcome, operation: operation, scope: targetScope,
                            certainty: .unknown, phase: .committing
                        ))
                    }
                    return .committed(next, nextFences)
                } catch let failure as Failure {
                    context.rollback()
                    context.refreshAllObjects()
                    if saveAttempted {
                        return .unknown(PrivateStoreFailure.make(
                            .unknownOutcome, operation: operation, scope: targetScope,
                            certainty: .unknown, phase: .committing
                        ))
                    }
                    return .failed(failure)
                } catch {
                    context.rollback()
                    context.refreshAllObjects()
                    if saveAttempted {
                        return .unknown(PrivateStoreFailure.make(
                            .unknownOutcome, operation: operation, scope: targetScope,
                            certainty: .unknown, phase: .committing
                        ))
                    }
                    return .failed(PrivateStoreFailure.make(
                        .persistenceFailure, operation: operation, scope: targetScope
                    ))
                }
            }
            switch outcome {
            case .failed(let failure):
                await gate.release()
                gateHeld = false
                throw failure
            case .unknown(let failure):
                await gate.suspendReservations(for: installationID)
                await gate.release()
                gateHeld = false
                throw failure
            case .committed(let record, let fences):
                do {
                    if request.mutation == .reserve, let afterReservationSave {
                        try await afterReservationSave()
                    }
                    try applyFileProtectionIfPresent(phase: .afterCommit)
                } catch {
                    await gate.suspendReservations(for: installationID)
                    await gate.release()
                    gateHeld = false
                    throw PrivateStoreFailure.make(
                        .unknownOutcome, operation: operation, scope: targetScope,
                        certainty: .unknown, phase: .committing
                    )
                }
                await gate.restoreReservations(for: installationID, authority: storeAuthority, identities: fences)
                await gate.release()
                gateHeld = false
                return record
            }
        } catch {
            if gateHeld { await gate.release() }
            throw error
        }
    }

    private struct HistoricalSourceRow {
        let key: String
        let ownerCode: Int16?
        let recordTypeCode: Int16?
        let codecVersion: Int64?
        let recordRevision: UInt64
        let scopeData: Data?
        let generationsData: Data?
        let operationData: Data?
        let payload: Data?
        let sourceDigest: String
    }

    private struct HistoricalClassificationDraft {
        let subject: HistoricalRecordSubject
        let sourceOperation: OperationIdentity
        let originalRecordRevision: UInt64
        let originalJournalRevision: UInt64
        let owner: String?
        let scope: Scope
        let generations: ContextGenerations
        let authorityRevision: UInt64
        let authorityRegistrationID: UUID?
        let authorityRegistrationInstanceID: UUID?
        let authorityRegistrationRevision: UInt64?
        let attemptID: UUID
        let sourceDigest: String
        let disposition: HistoricalRelationshipDisposition

        func record(appliedStoreRevision: UInt64) throws -> HistoricalClassificationRecord {
            let evidence = HistoricalEvidenceFingerprint(
                version: 1, subject: subject, sourceOperation: sourceOperation,
                originalRecordRevision: originalRecordRevision,
                originalJournalRevision: originalJournalRevision, owner: owner,
                scope: scope, generations: generations, authorityRevision: authorityRevision,
                registrationID: authorityRegistrationID,
                registrationInstanceID: authorityRegistrationInstanceID,
                registrationRevision: authorityRegistrationRevision,
                attemptID: attemptID, sourceDigest: sourceDigest, disposition: disposition
            )
            let evidenceBytes = try RecoveryRecordCodec.canonicalEncode(evidence)
            let evidenceDigest = Self.digest(evidenceBytes)
            return HistoricalClassificationRecord(
                version: HistoricalClassificationRecord.currentVersion,
                subject: subject, sourceOperation: sourceOperation,
                originalRecordRevision: originalRecordRevision,
                originalJournalRevision: originalJournalRevision, owner: owner,
                scope: scope, generations: generations, authorityRevision: authorityRevision,
                authorityRegistrationID: authorityRegistrationID,
                authorityRegistrationInstanceID: authorityRegistrationInstanceID,
                authorityRegistrationRevision: authorityRegistrationRevision,
                classificationAttemptID: attemptID, sourceDigest: sourceDigest,
                evidenceDigest: evidenceDigest, disposition: disposition,
                appliedStoreRevision: appliedStoreRevision
            )
        }

        private static func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func rawHistoricalSource(
        _ subject: HistoricalRecordSubject,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws -> HistoricalSourceRow? {
        let key: String
        switch subject {
        case .operation(let operationID):
            key = JournalStorageCodec.operationKey(installationID, operationID)
        case .event(let operationID, let revision):
            key = JournalStorageCodec.eventKey(operationID, revision)
        }
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        guard let row = rows.first else { return nil }
        guard let rawRevision = row.value(forKey: "recordRevision") as? String,
              let revision = UInt64(rawRevision), revision > 0 else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        let ownerCode = row.value(forKey: "ownerCode") as? Int16
        let recordTypeCode = row.value(forKey: "recordTypeCode") as? Int16
        let codecVersion = row.value(forKey: "codecVersion") as? Int64
        let scopeData = row.value(forKey: "scopeData") as? Data
        let generationsData = row.value(forKey: "generationsData") as? Data
        let operationData = row.value(forKey: "operationData") as? Data
        let payload = row.value(forKey: "payload") as? Data
        let material = HistoricalRawSourceFingerprint(
            key: key, ownerCode: ownerCode, recordTypeCode: recordTypeCode,
            codecVersion: codecVersion, recordRevision: revision,
            scopeData: scopeData, generationsData: generationsData,
            operationData: operationData, payload: payload
        )
        let bytes = try RecoveryRecordCodec.canonicalEncode(material)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return HistoricalSourceRow(
            key: key, ownerCode: ownerCode, recordTypeCode: recordTypeCode,
            codecVersion: codecVersion, recordRevision: revision,
            scopeData: scopeData, generationsData: generationsData,
            operationData: operationData, payload: payload, sourceDigest: digest
        )
    }

    private static func validateHistoricalOperationParent(
        _ source: HistoricalSourceRow,
        operationID: OperationID,
        owner: String,
        scope: Scope,
        generations: ContextGenerations,
        eventAttemptID: AttemptID
    ) throws {
        guard source.ownerCode == Int16.min,
              source.recordTypeCode == JournalRecordKind.operation.rawValue,
              source.codecVersion == JournalStorageEnvelope.currentVersion,
              let scopeData = source.scopeData, let generationsData = source.generationsData,
              let operationData = source.operationData, let payload = source.payload,
              let storedScope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeData),
              let storedGenerations = try? PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData),
              let storedIdentity = try? PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData),
              storedScope == scope, storedGenerations == generations,
              storedIdentity.operationID == operationID, storedIdentity.attemptID == eventAttemptID,
              try PrivatePersistenceKey.encode(storedScope) == scopeData,
              try PrivatePersistenceKey.encode(storedGenerations) == generationsData,
              try PrivatePersistenceKey.encode(storedIdentity) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        let envelope = try JournalStorageCodec.decode(JournalStorageEnvelope.self, from: payload)
        try envelope.validate(kind: .operation)
        let stored = try JournalStorageCodec.decode(JournalStoredOperation.self, from: envelope.payload)
        let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
        guard stored.operationID == operationID, stored.owner == owner,
              stored.scope == scope, stored.generations == generations,
              snapshot.operationID == operationID, snapshot.attemptID == eventAttemptID,
              snapshot.scope == scope, snapshot.generations == generations else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: storedIdentity, scope: scope)
        }
    }

    private struct HistoricalRawSourceFingerprint: Codable, Sendable {
        let key: String
        let ownerCode: Int16?
        let recordTypeCode: Int16?
        let codecVersion: Int64?
        let recordRevision: UInt64
        let scopeData: Data?
        let generationsData: Data?
        let operationData: Data?
        let payload: Data?
    }

    private static func makeHistoricalClassificationDraft(
        request: HistoricalClassificationRequest,
        source: HistoricalSourceRow,
        installationID: InstallationID,
        maximumStoreRevision: UInt64,
        schema: StoreSchema,
        context: NSManagedObjectContext
    ) throws -> HistoricalClassificationDraft {
        let fallbackOperation = OperationIdentity(
            operationID: request.subject.operationID,
            attemptID: AttemptID(rawValue: request.attemptID)
        )
        let decodedScope = source.scopeData.flatMap { try? PrivatePersistenceKey.decode(Scope.self, from: $0) }
        let decodedGenerations = source.generationsData.flatMap {
            try? PrivatePersistenceKey.decode(ContextGenerations.self, from: $0)
        }
        let decodedOperation = source.operationData.flatMap {
            try? PrivatePersistenceKey.decode(OperationIdentity.self, from: $0)
        }
        let metadataIsCanonical: Bool = {
            guard let decodedScope, let decodedGenerations, let decodedOperation,
                  let scopeData = source.scopeData, let generationsData = source.generationsData,
                  let operationData = source.operationData else { return false }
            return (try? PrivatePersistenceKey.encode(decodedScope)) == scopeData
                && (try? PrivatePersistenceKey.encode(decodedGenerations)) == generationsData
                && (try? PrivatePersistenceKey.encode(decodedOperation)) == operationData
        }()
        let scope = decodedScope ?? request.expectedStoreRevision.scope
        let generations = decodedGenerations ?? ContextGenerations()
        let rowOperation = decodedOperation ?? fallbackOperation
        guard metadataIsCanonical, rowOperation.operationID == request.subject.operationID,
              scope.installationID == installationID,
              (try? StoreRevision(
                  schemaID: StoreSchemaID(rawValue: UUID()), schemaVersion: 1,
                  scope: scope, generations: generations, value: 1
              )) != nil else {
            return HistoricalClassificationDraft(
                subject: request.subject, sourceOperation: fallbackOperation,
                originalRecordRevision: source.recordRevision,
                originalJournalRevision: source.recordRevision, owner: nil,
                scope: request.expectedStoreRevision.scope,
                generations: request.expectedStoreRevision.generations,
                authorityRevision: source.recordRevision,
                authorityRegistrationID: nil, authorityRegistrationInstanceID: nil,
                authorityRegistrationRevision: nil, attemptID: request.attemptID,
                sourceDigest: source.sourceDigest, disposition: .corrupt
            )
        }

        let expectedKind: JournalRecordKind
        switch request.subject {
        case .operation: expectedKind = .operation
        case .event: expectedKind = .committedEvent
        }
        var owner: String?
        var journalRevision = source.recordRevision
        var authorityRevision = source.recordRevision
        var registrationID: UUID?
        var registrationInstanceID: UUID?
        var registrationRevision: UInt64?
        var disposition: HistoricalRelationshipDisposition = .corrupt

        guard source.ownerCode == Int16.min,
              source.recordTypeCode == expectedKind.rawValue,
              source.codecVersion == JournalStorageEnvelope.currentVersion,
              let payload = source.payload,
              payload.count <= maximumEncodedRecordBytes else {
            return HistoricalClassificationDraft(
                subject: request.subject, sourceOperation: rowOperation,
                originalRecordRevision: source.recordRevision,
                originalJournalRevision: journalRevision, owner: nil,
                scope: scope, generations: generations, authorityRevision: authorityRevision,
                authorityRegistrationID: nil, authorityRegistrationInstanceID: nil,
                authorityRegistrationRevision: nil, attemptID: request.attemptID,
                sourceDigest: source.sourceDigest,
                disposition: source.codecVersion == nil || source.codecVersion != JournalStorageEnvelope.currentVersion
                    ? .unsupported(schemaVersion: source.codecVersion ?? -1) : .corrupt
            )
        }

        let envelope: JournalStorageEnvelope
        do {
            envelope = try JournalStorageCodec.decode(JournalStorageEnvelope.self, from: payload)
        } catch {
            disposition = .corrupt
            return HistoricalClassificationDraft(
                subject: request.subject, sourceOperation: rowOperation,
                originalRecordRevision: source.recordRevision, originalJournalRevision: journalRevision,
                owner: nil, scope: scope, generations: generations, authorityRevision: authorityRevision,
                authorityRegistrationID: nil, authorityRegistrationInstanceID: nil,
                authorityRegistrationRevision: nil, attemptID: request.attemptID,
                sourceDigest: source.sourceDigest, disposition: disposition
            )
        }
        guard envelope.formatIdentifier == JournalStorageEnvelope.identifier,
              envelope.version == JournalStorageEnvelope.currentVersion,
              envelope.kind == expectedKind.rawValue else {
            return HistoricalClassificationDraft(
                subject: request.subject, sourceOperation: rowOperation,
                originalRecordRevision: source.recordRevision, originalJournalRevision: journalRevision,
                owner: nil, scope: scope, generations: generations, authorityRevision: authorityRevision,
                authorityRegistrationID: nil, authorityRegistrationInstanceID: nil,
                authorityRegistrationRevision: nil, attemptID: request.attemptID,
                sourceDigest: source.sourceDigest,
                disposition: .unsupported(schemaVersion: envelope.version)
            )
        }

        do {
            switch request.subject {
            case .operation(let operationID):
                let stored = try JournalStorageCodec.decode(JournalStoredOperation.self, from: envelope.payload)
                let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
                guard stored.operationID == operationID,
                      snapshot.operationID == operationID,
                      snapshot.attemptID == rowOperation.attemptID,
                      stored.scope == scope, stored.generations == generations,
                      snapshot.scope == scope, snapshot.generations == generations,
                      let operationOwner = OperationOwner(rawValue: stored.owner) else {
                    disposition = .conflictingEvidence
                    break
                }
                owner = stored.owner
                journalRevision = snapshot.revision.rawValue
                let bindingKey = operationBindingKey(rowOperation)
                let bindings: JournalStoredOperationBindings?
                do {
                    bindings = try fetchJournalRecoveryRecord(
                        JournalStoredOperationBindings.self, kind: .journalOperationBinding,
                        key: bindingKey, scope: scope, generations: generations,
                        operation: rowOperation, maximumRevision: maximumStoreRevision, context: context
                    )
                } catch {
                    disposition = .conflictingEvidence
                    break
                }
                guard let bindings else {
                    disposition = .legacyUnknown
                    break
                }
                do {
                    try bindings.validate()
                    try validateOperationBinding(bindings, installationID: installationID, in: context)
                } catch {
                    disposition = .conflictingEvidence
                    break
                }
                guard bindings.operation == rowOperation, bindings.owner == operationOwner.rawValue,
                      bindings.scope == scope, bindings.generations == generations,
                      bindings.operationRevision <= snapshot.revision.rawValue else {
                    disposition = .conflictingEvidence
                    break
                }
                authorityRevision = bindings.appliedStoreRevision
                let resources = bindings.resources.sorted { $0.stableIdentity < $1.stableIdentity }
                let resolved = (bindings.resolutions ?? []).map(HistoricalOwnerResolutionEvidence.init)
                if bindings.state == .resourceFree && resources.isEmpty {
                    disposition = .explicitlyResourceFree
                } else if bindings.state == .ownerResolved && !resources.isEmpty,
                          Set(resolved.map(\.resource)) == Set(resources) {
                    let uniqueRegistrations = Set(resolved.map {
                        "\($0.authorityRegistrationID.uuidString):\($0.authorityInstanceID.uuidString):\($0.authorityRegistrationRevision)"
                    })
                    if uniqueRegistrations.count == 1, let first = resolved.first {
                        disposition = .ownerVerifiedResolution(resolved)
                        registrationID = first.authorityRegistrationID
                        registrationInstanceID = first.authorityInstanceID
                        registrationRevision = first.authorityRegistrationRevision
                    } else {
                        disposition = .conflictingEvidence
                    }
                } else if bindings.state == .bound && !resources.isEmpty {
                    disposition = .explicitlyMapped(resources: resources, resolved: resolved)
                } else {
                    disposition = .conflictingEvidence
                }

            case .event(let operationID, let eventSequence):
                let stored = try JournalStorageCodec.decode(JournalStoredCommittedEvent.self, from: envelope.payload)
                let event = try JournalStorageCodec.committedEvent(from: stored.archive)
                guard stored.operationID == operationID, stored.revision == eventSequence,
                      event.operationID == operationID, event.committedRevision == eventSequence,
                      event.owner.rawValue == stored.owner, stored.scope == scope,
                      stored.generations == generations, rowOperation.attemptID == event.attemptID else {
                    disposition = .conflictingEvidence
                    break
                }
                guard let parentSource = try rawHistoricalSource(
                    .operation(operationID), installationID: installationID, in: context
                ) else {
                    disposition = .missingEvidence
                    break
                }
                do {
                    try validateHistoricalOperationParent(
                        parentSource, operationID: operationID, owner: stored.owner,
                        scope: scope, generations: generations, eventAttemptID: event.attemptID
                    )
                } catch {
                    disposition = .conflictingEvidence
                    break
                }
                owner = stored.owner
                journalRevision = eventSequence.rawValue
                let mappingKey = eventObligationKey(rowOperation, revision: eventSequence.rawValue)
                let mapping: JournalStoredEventObligations?
                do {
                    mapping = try fetchJournalRecoveryRecord(
                        JournalStoredEventObligations.self, kind: .eventConsumerObligation,
                        key: mappingKey, scope: scope, generations: generations,
                        operation: rowOperation, maximumRevision: maximumStoreRevision, context: context
                    )
                } catch {
                    disposition = .conflictingEvidence
                    break
                }
                guard let mapping else {
                    disposition = .legacyUnknown
                    break
                }
                do {
                    try mapping.validate()
                    try validateEventObligations(mapping, installationID: installationID, in: context)
                } catch {
                    disposition = .conflictingEvidence
                    break
                }
                guard mapping.operation == rowOperation, mapping.owner == stored.owner,
                      mapping.scope == scope, mapping.generations == generations,
                      mapping.eventRevision == eventSequence.rawValue else {
                    disposition = .conflictingEvidence
                    break
                }
                authorityRevision = mapping.appliedStoreRevision
                let resources = Array(Set(mapping.obligations.map(\.resource)))
                    .sorted { $0.stableIdentity < $1.stableIdentity }
                let resolved = (mapping.resolutions ?? []).map(HistoricalOwnerResolutionEvidence.init)
                if mapping.state == .resourceFree && resources.isEmpty {
                    disposition = .explicitlyResourceFree
                } else if mapping.state == .ownerResolved && !resources.isEmpty,
                          Set(resolved.map(\.resource)) == Set(resources) {
                    let uniqueRegistrations = Set(resolved.map {
                        "\($0.authorityRegistrationID.uuidString):\($0.authorityInstanceID.uuidString):\($0.authorityRegistrationRevision)"
                    })
                    if uniqueRegistrations.count == 1, let first = resolved.first {
                        disposition = .ownerVerifiedResolution(resolved)
                        registrationID = first.authorityRegistrationID
                        registrationInstanceID = first.authorityInstanceID
                        registrationRevision = first.authorityRegistrationRevision
                    } else {
                        disposition = .conflictingEvidence
                    }
                } else if mapping.state == .mapped && !resources.isEmpty {
                    disposition = .explicitlyMapped(resources: resources, resolved: resolved)
                } else {
                    disposition = .conflictingEvidence
                }
            }
        } catch {
            // A malformed original record is distinct from an absent or conflicting mapping.
            disposition = .corrupt
            owner = nil
        }

        return HistoricalClassificationDraft(
            subject: request.subject, sourceOperation: rowOperation,
            originalRecordRevision: source.recordRevision, originalJournalRevision: journalRevision,
            owner: owner, scope: scope, generations: generations,
            authorityRevision: max(1, authorityRevision),
            authorityRegistrationID: registrationID,
            authorityRegistrationInstanceID: registrationInstanceID,
            authorityRegistrationRevision: registrationRevision,
            attemptID: request.attemptID, sourceDigest: source.sourceDigest,
            disposition: disposition
        )
    }

    private static func loadHistoricalClassification(
        _ subject: HistoricalRecordSubject,
        installationID: InstallationID,
        maximumStoreRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> (record: HistoricalClassificationRecord, rowRevision: UInt64)? {
        let key = RecoveryRecordCodec.key(
            kind: .historicalClassification,
            identity: "\(installationID.rawValue.uuidString.lowercased()):\(subject.stableIdentity)"
        )
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.historicalClassification.rawValue,
              let storedCodecVersion = row.value(forKey: "codecVersion") as? Int64,
              storedCodecVersion == 1,
              let rowRevisionText = row.value(forKey: "recordRevision") as? String,
              let rowRevision = UInt64(rowRevisionText), rowRevision > 0,
              rowRevision <= maximumStoreRevision,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            if let version = row.value(forKey: "codecVersion") as? Int64, version != 1 {
                throw HistoricalClassificationFailure.incompatibleClassificationVersion(Int(version))
            }
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        guard scope.installationID == installationID,
              try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              try PrivatePersistenceKey.encode(operation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let record: HistoricalClassificationRecord
        do {
            record = try RecoveryRecordCodec.decode(
                HistoricalClassificationRecord.self, from: payload,
                kind: .historicalClassification, key: key
            )
        } catch {
            throw HistoricalClassificationFailure.corruptClassification
        }
        guard record.version == HistoricalClassificationRecord.currentVersion else {
            throw HistoricalClassificationFailure.incompatibleClassificationVersion(record.version)
        }
        try record.validate(expectedOperation: operation, expectedScope: scope,
                            rowRevision: record.originalRecordRevision,
                            maximumStoreRevision: maximumStoreRevision)
        guard record.subject == subject, record.generations == generations,
              record.sourceOperation == operation, record.appliedStoreRevision == rowRevision,
              record.originalRecordRevision < rowRevision,
              record.authorityRevision <= maximumStoreRevision else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        try validateHistoricalClassificationSource(record, installationID: installationID, in: context)
        return (record, rowRevision)
    }

    private static func validateHistoricalClassificationSource(
        _ record: HistoricalClassificationRecord,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws {
        guard let source = try rawHistoricalSource(
            record.subject, installationID: installationID, in: context
        ), source.recordRevision == record.originalRecordRevision,
           source.sourceDigest == record.sourceDigest else {
            throw HistoricalClassificationFailure.staleClassification
        }
    }

    /// Reconciles an exact prior hold resolution only with the same currently registered owner
    /// identity and no live view. A new resolution requires the file-private proof created after a
    /// complete owner scan and the live recovery view. The mapping update and installation
    /// revision CAS commit together.
    func resolveRecoveryHold(
        _ approval: RecoveryHoldResolutionApproval,
        authority: VerifiedOwnerHoldResolutionAuthority?,
        view: ResourceRecoveryView?,
        schema: StoreSchema
    ) async throws -> RecoveryHoldResolutionReceipt? {
        let request = approval.request
        let resource = request.resource
        let scope = resource.key.partition.scope
        guard Self.supportsRecoveryProtocol(schema.version),
              case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              request.owner == approval.approvingOwner,
              request.owner == resource.key.partition.owner,
              request.expectedStoreRevision.schemaID == schema.id,
              request.expectedStoreRevision.schemaVersion == schema.version,
              request.expectedStoreRevision.scope == (try Scope(installationID: installationID)),
              request.expectedStoreRevision.generations == ContextGenerations() else {
            throw PrivateStoreFailure.make(.invalidInput, scope: scope)
        }
        let operation: OperationIdentity
        switch request.subject {
        case .operation(let identity), .event(let identity, _, _): operation = identity
        }
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: scope)
        }
        if let view {
            guard let authority, authority.covers(request), view.revision == request.expectedStoreRevision,
                  !view.deadline.isExpired(at: clock.now()) else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: scope)
            }
        } else if authority == nil {
            throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: scope)
        }

        let installationID = self.installationID
        let gate = PrivateStoreProcessGate.shared
        await gate.acquireAdmissionBarrier()
        var gateHeld = true
        do {
            guard !Task.isCancelled else {
                throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: scope)
            }
            guard case .ready = readiness, openedSchema.id == schema.id,
                  openedSchema.version == schema.version,
                  let context = writerContext, let storeAuthority, storeAuthority.isHeld else {
                throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: scope)
            }
            if authority != nil {
                try await gate.requireReservationState(for: installationID, authority: storeAuthority)
            }

            let fault = armedFault
            let transactionClock = self.clock
            let usesHoldFault = authority != nil && view != nil && (fault == .failAfterFirstMutation
                || fault == .saveFailedBeforeCommit || fault == .unknownAfterSave
            )
            if usesHoldFault { armedFault = .none }
            let result = await context.perform { () -> Result<PrivateHoldResolutionResult?, Failure> in
                do {
                    context.refreshAllObjects()
                    let currentValue = try Self.storeMetadataRevision(
                        schema: schema,
                        installationID: installationID,
                        in: context
                    )
                    let currentRevision = try StoreRevision(
                        schemaID: schema.id,
                        schemaVersion: schema.version,
                        scope: Scope(installationID: installationID),
                        generations: ContextGenerations(),
                        value: currentValue
                    )
                    let recovery = try Self.readRecoveryRows(
                        schema: schema,
                        installationID: installationID,
                        revision: currentValue,
                        in: context
                    )
                    let archive = JournalRecoveryResourceArchive(resource)
                    let resolved: PrivateHoldResolutionResult?

                    switch request.subject {
                    case .operation(let identity):
                        guard identity == operation,
                              let stored = try Self.loadJournalOperationBindings(
                                identity, installationID: installationID, maximumRevision: currentValue, in: context
                              ), stored.resources.contains(archive) else {
                            throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                        }
                        try Self.validateOperationBinding(stored, installationID: installationID, in: context)
                        if let prior = stored.resolutions?.first(where: { $0.resource == archive }) {
                            // A same-attempt retry is accepted only for the original exact request;
                            // new attempts cannot consume a previously resolved hold again.
                            guard try Self.matchesResolutionRequest(
                                prior, request: request, operation: identity, consumer: nil, eventRevision: nil,
                                authority: authority
                            ) else {
                                throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                            }
                            resolved = PrivateHoldResolutionResult(revision: currentRevision, alreadyResolved: true)
                        } else {
                            guard !recovery.resolutionAttemptIDs.contains(request.resolutionAttemptID),
                                  stored.state == .bound else {
                                throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                            }
                            guard let authority, let view else {
                                return .success(nil)
                            }
                            guard view.revision == request.expectedStoreRevision,
                                  !view.deadline.isExpired(at: transactionClock.now()), currentRevision == view.revision else {
                                throw PrivateStoreFailure.make(.staleGeneration, operation: identity, scope: scope)
                            }
                            try Self.requireUnreserved(resource, operation: identity, recovery: recovery)
                            let nextValue = try Self.incremented(currentValue, scope: scope)
                            let resolution = try Self.makeHoldResolution(
                                request: request,
                                authority: authority,
                                consumer: nil,
                                appliedStoreRevision: nextValue
                            )
                            let resolutions = (stored.resolutions ?? []) + [resolution]
                            let next = JournalStoredOperationBindings(
                                operation: stored.operation,
                                owner: stored.owner,
                                scope: stored.scope,
                                generations: stored.generations,
                                operationRevision: stored.operationRevision,
                                operationState: stored.operationState,
                                appliedStoreRevision: nextValue,
                                state: Set(resolutions.map(\.resource)) == Set(stored.resources) ? .ownerResolved : .bound,
                                resources: stored.resources,
                                resolutions: resolutions
                            )
                            try next.validate()
                            try Self.writeJournalRecoveryRecord(
                                next,
                                kind: .journalOperationBinding,
                                key: Self.operationBindingKey(identity),
                                scope: next.scope,
                                generations: next.generations,
                                operation: identity,
                                revision: nextValue,
                                context: context
                            )
                            if fault == .failAfterFirstMutation {
                                throw PrivateStoreFailure.make(.persistenceFailure, operation: identity, scope: scope)
                            }
                            try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                            guard try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context) == nextValue else {
                                throw PrivateStoreFailure.make(.integrityFailure, operation: identity, scope: scope)
                            }
                            if Task.isCancelled {
                                throw PrivateStoreFailure.make(.cancelled, operation: identity, scope: scope)
                            }
                            if fault == .saveFailedBeforeCommit {
                                throw PrivateStoreFailure.make(.persistenceFailure, operation: identity, scope: scope)
                            }
                            let committedRevision = try StoreRevision(
                                schemaID: schema.id,
                                schemaVersion: schema.version,
                                scope: Scope(installationID: installationID),
                                generations: ContextGenerations(),
                                value: nextValue
                            )
                            try context.save()
                            if fault == .unknownAfterSave {
                                throw PrivateStoreFailure.make(
                                    .unknownOutcome, operation: identity, scope: scope,
                                    certainty: .unknown, phase: .committing
                                )
                            }
                            resolved = PrivateHoldResolutionResult(revision: committedRevision, alreadyResolved: false)
                        }

                    case .event(let identity, let eventRevision, let consumer):
                        guard identity == operation,
                              let stored = try Self.loadJournalEventObligations(
                                identity, revision: eventRevision.rawValue,
                                installationID: installationID, maximumRevision: currentValue, in: context
                              ),
                              stored.obligations.contains(where: {
                                  $0.resource == archive && $0.consumer == consumer.rawValue
                              }) else {
                            throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                        }
                        try Self.validateEventObligations(stored, installationID: installationID, in: context)
                        if let prior = stored.resolutions?.first(where: {
                            $0.resource == archive && $0.consumer == consumer.rawValue
                        }) {
                            guard try Self.matchesResolutionRequest(
                                prior, request: request, operation: identity, consumer: consumer.rawValue,
                                eventRevision: eventRevision.rawValue, authority: authority
                            ) else {
                                throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                            }
                            resolved = PrivateHoldResolutionResult(revision: currentRevision, alreadyResolved: true)
                        } else {
                            guard !recovery.resolutionAttemptIDs.contains(request.resolutionAttemptID),
                                  stored.state == .mapped else {
                                throw PrivateStoreFailure.make(.userRejected, operation: identity, scope: scope)
                            }
                            guard let authority, let view else {
                                return .success(nil)
                            }
                            guard view.revision == request.expectedStoreRevision,
                                  !view.deadline.isExpired(at: transactionClock.now()), currentRevision == view.revision else {
                                throw PrivateStoreFailure.make(.staleGeneration, operation: identity, scope: scope)
                            }
                            try Self.requireUnreserved(resource, operation: identity, recovery: recovery)
                            let nextValue = try Self.incremented(currentValue, scope: scope)
                            let resolution = try Self.makeHoldResolution(
                                request: request,
                                authority: authority,
                                consumer: consumer.rawValue,
                                appliedStoreRevision: nextValue
                            )
                            let resolutions = (stored.resolutions ?? []) + [resolution]
                            let resolvedHolds = Set(resolutions.compactMap { value in
                                value.consumer.map { JournalStoredEventObligationIdentity(resource: value.resource, consumer: $0) }
                            })
                            let allResolved = resolvedHolds == Set(stored.obligations.map {
                                JournalStoredEventObligationIdentity(resource: $0.resource, consumer: $0.consumer)
                            })
                            let next = JournalStoredEventObligations(
                                operation: stored.operation,
                                owner: stored.owner,
                                scope: stored.scope,
                                generations: stored.generations,
                                eventRevision: stored.eventRevision,
                                appliedStoreRevision: nextValue,
                                state: allResolved ? .ownerResolved : .mapped,
                                obligations: stored.obligations,
                                resolutions: resolutions
                            )
                            try next.validate()
                            try Self.writeJournalRecoveryRecord(
                                next,
                                kind: .eventConsumerObligation,
                                key: Self.eventObligationKey(identity, revision: eventRevision.rawValue),
                                scope: next.scope,
                                generations: next.generations,
                                operation: identity,
                                revision: nextValue,
                                context: context
                            )
                            if fault == .failAfterFirstMutation {
                                throw PrivateStoreFailure.make(.persistenceFailure, operation: identity, scope: scope)
                            }
                            try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                            guard try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context) == nextValue else {
                                throw PrivateStoreFailure.make(.integrityFailure, operation: identity, scope: scope)
                            }
                            if Task.isCancelled {
                                throw PrivateStoreFailure.make(.cancelled, operation: identity, scope: scope)
                            }
                            if fault == .saveFailedBeforeCommit {
                                throw PrivateStoreFailure.make(.persistenceFailure, operation: identity, scope: scope)
                            }
                            let committedRevision = try StoreRevision(
                                schemaID: schema.id,
                                schemaVersion: schema.version,
                                scope: Scope(installationID: installationID),
                                generations: ContextGenerations(),
                                value: nextValue
                            )
                            try context.save()
                            if fault == .unknownAfterSave {
                                throw PrivateStoreFailure.make(
                                    .unknownOutcome, operation: identity, scope: scope,
                                    certainty: .unknown, phase: .committing
                                )
                            }
                            resolved = PrivateHoldResolutionResult(revision: committedRevision, alreadyResolved: false)
                        }
                    }
                    return .success(resolved)
                } catch let failure as Failure {
                    context.rollback()
                    context.refreshAllObjects()
                    return .failure(failure)
                } catch {
                    context.rollback()
                    context.refreshAllObjects()
                    return .failure(PrivateStoreFailure.make(.persistenceFailure, operation: operation, scope: scope))
                }
            }
            await gate.release()
            gateHeld = false
            let value = try result.get()
            guard let value else { return nil }
            return try RecoveryHoldResolutionReceipt(
                approval: approval,
                committedRevision: value.revision,
                alreadyResolved: value.alreadyResolved
            )
        } catch {
            if gateHeld { await gate.release() }
            throw error
        }
    }

    /// Owner-bound read path for the existing private recovery-binding rows. The result is
    /// captured under the same store gate and revision as the requested recovery view; no owner
    /// payloads or protected Keychain values are read.
    func recoveryBindingSnapshot(
        schema: StoreSchema,
        expectedRevision: StoreRevision
    ) async throws -> RecoveryResourceInventorySnapshot {
        guard Self.supportsRecoveryProtocol(schema.version),
              expectedRevision.schemaID == schema.id,
              expectedRevision.schemaVersion == schema.version,
              expectedRevision.scope == (try Scope(installationID: installationID)),
              expectedRevision.generations == ContextGenerations(),
              case .ready = readiness,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.staleGeneration, scope: expectedRevision.scope)
        }
        if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: expectedRevision.scope) }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        do {
            let values = try await context.perform { () throws -> RecoveryResourceInventorySnapshot in
                context.refreshAllObjects()
                let currentRevision = try Self.storeMetadataRevision(
                    schema: schema, installationID: installationID, in: context
                )
                guard currentRevision == expectedRevision.value else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: expectedRevision.scope)
                }
                let rows = try Self.readRecoveryRows(
                    schema: schema, installationID: installationID, revision: currentRevision, in: context
                )
                let exactMappedIdentities = Array(Set(rows.inventoryIdentities)).sorted {
                    $0.stableIdentity < $1.stableIdentity
                }
                return RecoveryResourceInventorySnapshot(
                    ownerBindings: rows.ownerBindings,
                    exactMappedIdentities: exactMappedIdentities
                )
            }
            await PrivateStoreProcessGate.shared.release()
            return values
        } catch {
            await PrivateStoreProcessGate.shared.release()
            throw error
        }
    }

    /// M04 reads one exact protected scope across all provider generations. Use
    /// the same store revision for the logical rows and their physical bindings.
    func providerOwnerSnapshot(
        scope: Scope, schema: StoreSchema, expected: StoreRevision? = nil
    ) async throws -> ProviderOwnerSnapshot {
        let installation = installationID
        let rootScope = try Scope(installationID: installation)
        guard schema.version >= Self.ownerContinuityWriterSchemaVersion,
              scope.installationID == installation,
              scope.teamID == nil, scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              case .ready = readiness, let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        try expected?.validate(schema: schema, scope: rootScope, generations: ContextGenerations())
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let snapshot = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                guard expected?.value == nil || expected?.value == revision else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: scope)
                }
                let scopedView = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: rootScope,
                                                   generations: ContextGenerations(), value: revision)
                let query = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                query.predicate = NSPredicate(format: "ownerCode == %d", PrivatePersistenceKey.ownerCode(.anisette))
                query.fetchLimit = Self.maximumConfigurationRows + 1
                query.fetchBatchSize = 128
                let rows = try context.fetch(query)
                guard rows.count <= Self.maximumConfigurationRows else {
                    return ProviderOwnerSnapshot(revision: scopedView, rows: [], bindings: [], issue: .partial)
                }
                var records: [ProviderOwnerRow] = []
                var issue: RecoveryInventoryIssue?
                for row in rows {
                    if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: scope) }
                    guard let scopeBytes = row.value(forKey: "scopeData") as? Data,
                          let rowScope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeBytes),
                          rowScope.installationID == installation else {
                        issue = .corrupt
                        continue
                    }
                    guard rowScope.accountID == scope.accountID else { continue }
                    do {
                        let record = try Self.providerOwnerRow(row, scope: rowScope, schema: schema, in: context)
                        guard try record.state.scope.protectedStorageScope() == scope else {
                            issue = .corrupt
                            continue
                        }
                        records.append(record)
                    } catch {
                        issue = .corrupt
                    }
                }
                let recovery = try Self.readRecoveryRows(schema: schema, installationID: installation,
                                                         revision: revision, in: context)
                let bindings = recovery.ownerBindings.filter {
                    $0.holder == .anisette && $0.identity.family == .anisetteState && $0.identity.scope == scope
                }
                return ProviderOwnerSnapshot(revision: scopedView, rows: records, bindings: bindings, issue: issue)
            }
            await gate.release()
            return snapshot
        } catch {
            await gate.release()
            throw error
        }
    }

    private static func providerOwnerRow(
        _ row: NSManagedObject, scope: Scope, schema: StoreSchema, in context: NSManagedObjectContext
    ) throws -> ProviderOwnerRow {
        guard let scopeBytes = row.value(forKey: "scopeData") as? Data,
              let generationBytes = row.value(forKey: "generationsData") as? Data,
              let operationBytes = row.value(forKey: "operationData") as? Data,
              let revision = parseRevision(row.value(forKey: "recordRevision")), revision > 0,
              let fingerprint = row.value(forKey: "keyFingerprint") as? String,
              let type = row.value(forKey: "recordTypeCode") as? Int16,
              let version = row.value(forKey: "codecVersion") as? Int64,
              let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumEncodedRecordBytes else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationBytes)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationBytes)
        let record = try PrivateOwnerRecordCodec.decode(typeCode: type, version: version, payload: payload)
        guard case .provider(let state) = record,
              fingerprint == (try PrivatePersistenceKey.record(record.key)),
              scopeBytes == (try PrivatePersistenceKey.encode(scope)),
              generationBytes == (try PrivatePersistenceKey.encode(generations)),
              operationBytes == (try PrivatePersistenceKey.encode(operation)) else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        try record.validate(owner: .anisette, operation: operation, scope: scope, generations: generations)
        try state.scope.validate(operation: operation)
        let current = try currentRevision(for: PrivatePersistenceKey.scope(scope, generations: generations),
            scopeBytes: scopeBytes, generationsBytes: generationBytes, schema: schema, in: context)
        guard revision <= current else { throw PrivateStoreFailure.make(.integrityFailure, scope: scope) }
        return ProviderOwnerRow(state: state, scopeRevision: try StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
            scope: scope, generations: generations, value: current), rowRevision: revision, operation: operation, fingerprint: fingerprint)
    }

    func commitProviderOwnerMutation(
        _ plan: OwnerMutationPlan, expectedRevision: StoreRevision, observed: StoreRevision,
        files: [ProtectedFileReference], fileStore: ProtectedFileStore?
    ) async throws -> CommitReceipt {
        let changesProvider: Bool
        if case .upsert(.provider) = plan.mutations.first { changesProvider = true } else { changesProvider = false }
        guard let schema = openedSchema, schema.version >= Self.ownerContinuityWriterSchemaVersion,
              plan.owner == .anisette, plan.mutations.count == 1,
              files.count <= AnisetteRepository.maximumFileCommitments,
              Set(files.map(\.id)).count == files.count,
              files.allSatisfy({
                  changesProvider && $0.owner == .anisette && $0.scope == plan.scope
                      && $0.generations == plan.generations && $0.revision == 2
              }) else {
            throw PrivateStoreFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        try observed.validate(schema: schema, scope: Scope(installationID: installationID), generations: ContextGenerations())
        return try await commit(.ownerChanges(plan), expectedRevision: expectedRevision,
            configuration: nil, providerAdmission: ProviderCommitAdmission(
                storeRevision: observed, files: files, fileStore: fileStore, deadline: plan.deadline
            ))
    }

    /// A reconciliation read cannot dispatch the batch. If a newer batch replaced
    /// this scope's ledger and exact history is unavailable, the result stays unknown.
    func reconcileProviderOwnerMutation(
        _ plan: OwnerMutationPlan, expected: StoreRevision, schema: StoreSchema, files: [ProtectedFileReference]
    ) async throws -> CommitReceipt? {
        let batch = OwnerMutationBatch.ownerChanges(plan)
        guard plan.owner == .anisette, plan.scope.installationID == installationID,
              case .ready = readiness, openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, operation: plan.operation, scope: plan.scope)
        }
        try expected.validate(schema: schema, scope: plan.scope, generations: plan.generations)
        let encoded = try PrivateOwnerMutationCodec.encode(batch)
        let identity = try PrivateCommitIdentityBuilder.make(batch: batch, expectedRevision: expected,
            schema: schema, encodedBatch: encoded, providerFiles: files)
        let scopeBytes = try PrivatePersistenceKey.encode(plan.scope)
        let generationsBytes = try PrivatePersistenceKey.encode(plan.generations)
        let scopeKey = try PrivatePersistenceKey.scope(plan.scope, generations: plan.generations)
        let installation = installationID
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let receipt = try await context.perform { () throws -> CommitReceipt? in
                context.refreshAllObjects()
                _ = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                let current = try Self.currentRevision(for: scopeKey, scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes, schema: schema, in: context)
                if current == expected.value { return nil }
                let ledger = try Self.readCommitLedger(scopeKey: scopeKey, scopeBytes: scopeBytes,
                                                      generationsBytes: generationsBytes, in: context)
                if let ledger, ledger.batchID == identity.batchID, ledger.operation == identity.operation,
                   ledger.expectedRevision == identity.expectedRevision, ledger.resultingRevision == current,
                   ledger.mutationDigest == identity.mutationDigest {
                    return try CommitReceipt(batch: batch, expectedRevision: expected,
                                             resultingRevision: expected.successor(), disposition: .committed)
                }
                let failure = PrivateStoreFailure.make(.unknownOutcome, operation: plan.operation, scope: plan.scope,
                                                       certainty: .unknown, phase: .observing)
                return try CommitReceipt(batch: batch, expectedRevision: expected, resultingRevision: nil,
                                         disposition: .unknown(failure))
            }
            await gate.release()
            return receipt
        } catch {
            await gate.release()
            throw error
        }
    }

    /// Persists an exclusive physical reservation with the installation revision CAS. This is
    /// an internal admission primitive; owner approval and deletion remain unavailable at P11.
    func reserveRecoveryResource(
        _ identity: RecoveryPhysicalResourceIdentity,
        id: UUID,
        operation: OperationIdentity,
        expectedStoreRevision: StoreRevision,
        recoverySessionID: UUID,
        schema: StoreSchema
    ) async throws -> StoreRevision {
        guard Self.supportsRecoveryProtocol(schema.version),
              identity.installationID == installationID,
              expectedStoreRevision.scope == (try Scope(installationID: installationID)),
              expectedStoreRevision.schemaID == schema.id,
              expectedStoreRevision.schemaVersion == schema.version,
              expectedStoreRevision.generations == ContextGenerations(),
              recoverySessionID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")! else {
            throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: identity.scope)
        }
        guard !Task.isCancelled else { throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: identity.scope) }
        let gate = PrivateStoreProcessGate.shared
        await gate.acquireAdmissionBarrier()
        do {
            // A cancellation while waiting for readers must not create a reservation.
            // Once admitted, commit and publication run to completion as one effect.
            guard !Task.isCancelled else {
                throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: identity.scope)
            }
            guard case .ready = readiness, openedSchema?.id == schema.id, openedSchema?.version == schema.version,
                  let context = writerContext, let authority = storeAuthority, authority.isHeld else {
                throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: identity.scope)
            }
            try await gate.requireReservationState(for: installationID, authority: authority)
            let installationID = self.installationID
            let next = try expectedStoreRevision.successor()
            let unknown = PrivateStoreFailure.make(
                .unknownOutcome, operation: operation, scope: identity.scope, certainty: .unknown, phase: .committing
            )
            let identities: [RecoveryPhysicalResourceIdentity]
            do {
                identities = try await context.perform {
                    context.refreshAllObjects()
                    var saveAttempted = false
                    do {
                        let current = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                        guard current == expectedStoreRevision.value else {
                            throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: identity.scope)
                        }
                        let recovery = try Self.readRecoveryRows(
                            schema: schema, installationID: installationID, revision: current, in: context
                        )
                        guard recovery.count < 100_000 else {
                            throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: identity.scope)
                        }
                        guard !recovery.reservationIDs.contains(id),
                              !recovery.identities.contains(where: { $0.conflicts(with: identity) }),
                              !recovery.bindings.contains(where: { $0.conflicts(with: identity) }) else {
                            throw PrivateStoreFailure.make(.userRejected, operation: operation, scope: identity.scope)
                        }
                        try Self.validateUnreferencedReservation(identity, operation: operation, in: context)
                        let key = RecoveryRecordCodec.key(kind: .reservation, identity: identity.stableIdentity)
                        let payload = RecoveryReservationPayload(id: id, identity: identity, operation: operation,
                                                                 expectedStoreRevision: current,
                                                                 recoverySessionID: recoverySessionID)
                        try payload.validate(scope: identity.scope, generations: identity.generations)
                        let row = NSManagedObject(entity: try Self.entity(named: "OwnerRecord", in: context), insertInto: context)
                        row.setValue(key, forKey: "keyFingerprint")
                        row.setValue(Int16.min, forKey: "ownerCode")
                        row.setValue(RecoveryRecordKind.reservation.rawValue, forKey: "recordTypeCode")
                        row.setValue(try PrivatePersistenceKey.encode(identity.scope), forKey: "scopeData")
                        row.setValue(try PrivatePersistenceKey.encode(identity.generations), forKey: "generationsData")
                        row.setValue(try PrivatePersistenceKey.encode(operation), forKey: "operationData")
                        row.setValue(String(next.value), forKey: "recordRevision")
                        row.setValue(Int64(1), forKey: "codecVersion")
                        row.setValue(try RecoveryRecordCodec.encode(payload, kind: .reservation, key: key), forKey: "payload")
                        try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                        let nextFences = recovery.identities + [identity]
                        saveAttempted = true
                        try context.save()
                        return nextFences
                    } catch {
                        context.rollback()
                        if saveAttempted { throw unknown }
                        throw error
                    }
                }
                if let afterReservationSave {
                    do { try await afterReservationSave() } catch { throw unknown }
                }
            } catch let failure as Failure where failure.code == .unknownOutcome || failure.code == .integrityFailure {
                // The durable save or the prior fence set could not be established. Physical
                // admission stays unavailable until a fresh open restores durable evidence.
                await gate.suspendReservations(for: installationID)
                throw failure
            }
            // The already validated fence set is published before this barrier releases.
            // No fetch or fallible receipt construction occurs after the save.
            await gate.restoreReservations(for: installationID, authority: authority, identities: identities)
            await gate.release()
            return next
        } catch {
            await gate.release()
            throw (error as? Failure) ?? PrivateStoreFailure.make(
                .persistenceFailure, operation: operation, scope: identity.scope, phase: .committing
            )
        }
    }

    static func makeModel() -> NSManagedObjectModel {
        let model = NSManagedObjectModel()
        let metadata = makeEntity(
            name: "StoreMetadata",
            attributes: [
                attribute("key", .stringAttributeType, optional: false),
                attribute("schemaID", .stringAttributeType, optional: false),
                attribute("schemaVersion", .integer64AttributeType, optional: false),
                attribute("installationID", .stringAttributeType, optional: false),
                attribute("revisionValue", .stringAttributeType, optional: false)
            ],
            uniqueConstraints: [["key"]]
        )
        let revision = makeEntity(
            name: "ScopeRevision",
            attributes: [
                attribute("scopeKey", .stringAttributeType, optional: false),
                attribute("scopeData", .binaryDataAttributeType, optional: false),
                attribute("generationsData", .binaryDataAttributeType, optional: false),
                attribute("revisionValue", .stringAttributeType, optional: false),
                attribute("schemaID", .stringAttributeType, optional: false),
                attribute("schemaVersion", .integer64AttributeType, optional: false)
            ],
            uniqueConstraints: [["scopeKey"]]
        )
        let record = makeEntity(
            name: "OwnerRecord",
            attributes: [
                attribute("keyFingerprint", .stringAttributeType, optional: false),
                attribute("ownerCode", .integer16AttributeType, optional: false),
                attribute("recordTypeCode", .integer16AttributeType, optional: false),
                attribute("scopeData", .binaryDataAttributeType, optional: false),
                attribute("generationsData", .binaryDataAttributeType, optional: false),
                attribute("operationData", .binaryDataAttributeType, optional: false),
                attribute("recordRevision", .stringAttributeType, optional: false),
                attribute("codecVersion", .integer64AttributeType, optional: false),
                attribute("payload", .binaryDataAttributeType, optional: false)
            ],
            uniqueConstraints: [["keyFingerprint"]]
        )
        model.entities = [metadata, revision, record]
        return model
    }

    private static func makeEntity(
        name: String,
        attributes: [NSAttributeDescription],
        uniqueConstraints: [[String]]
    ) -> NSEntityDescription {
        let entity = NSEntityDescription()
        entity.name = name
        entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        entity.properties = attributes
        entity.uniquenessConstraints = uniqueConstraints
        return entity
    }

    private static func attribute(
        _ name: String,
        _ type: NSAttributeType,
        optional: Bool
    ) -> NSAttributeDescription {
        let value = NSAttributeDescription()
        value.name = name
        value.attributeType = type
        value.isOptional = optional
        return value
    }

    private static func entity(named name: String, in context: NSManagedObjectContext) throws -> NSEntityDescription {
        guard let coordinator = context.persistentStoreCoordinator,
              let entity = coordinator.managedObjectModel.entitiesByName[name] else {
            throw PrivateStoreFailure.make(.invariantViolation)
        }
        return entity
    }

    private static func currentRevision(
        for key: String,
        scopeBytes: Data,
        generationsBytes: Data,
        schema: StoreSchema,
        in context: NSManagedObjectContext
    ) throws -> UInt64 {
        let request = NSFetchRequest<NSManagedObject>(entityName: "ScopeRevision")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "scopeKey == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let row = rows.first else { return 0 }
        guard row.value(forKey: "scopeData") as? Data == scopeBytes,
              row.value(forKey: "generationsData") as? Data == generationsBytes,
              row.value(forKey: "schemaID") as? String == schema.id.rawValue.uuidString,
              row.value(forKey: "schemaVersion") as? Int64 == Int64(schema.version),
              let value = parseRevision(row.value(forKey: "revisionValue")) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return value
    }

    private static func writeRevision(
        _ revision: StoreRevision,
        key: String,
        scopeBytes: Data,
        generationsBytes: Data,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "ScopeRevision")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "scopeKey == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure, scope: revision.scope) }
        let row: NSManagedObject
        if let existing = rows.first {
            guard existing.value(forKey: "scopeData") as? Data == scopeBytes,
                  existing.value(forKey: "generationsData") as? Data == generationsBytes,
                  existing.value(forKey: "schemaID") as? String == revision.schemaID.rawValue.uuidString,
                  existing.value(forKey: "schemaVersion") as? Int64 == Int64(revision.schemaVersion) else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: revision.scope)
            }
            row = existing
        } else {
            row = NSManagedObject(
                entity: try entity(named: "ScopeRevision", in: context),
                insertInto: context
            )
        }
        row.setValue(key, forKey: "scopeKey")
        row.setValue(scopeBytes, forKey: "scopeData")
        row.setValue(generationsBytes, forKey: "generationsData")
        row.setValue(String(revision.value), forKey: "revisionValue")
        row.setValue(revision.schemaID.rawValue.uuidString, forKey: "schemaID")
        row.setValue(Int64(revision.schemaVersion), forKey: "schemaVersion")
    }

    private static func commitLedgerKey(for scopeKey: String) -> String {
        "!bystore-commit-ledger-v1!\(scopeKey)"
    }

    private static func readCommitLedger(
        scopeKey: String,
        scopeBytes: Data,
        generationsBytes: Data,
        in context: NSManagedObjectContext
    ) throws -> PrivateCommitLedger? {
        let key = commitLedgerKey(for: scopeKey)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == 0,
              row.value(forKey: "scopeData") as? Data == scopeBytes,
              row.value(forKey: "generationsData") as? Data == generationsBytes,
              row.value(forKey: "codecVersion") as? Int64 == 1,
              let revisionText = row.value(forKey: "recordRevision") as? String,
              let rowRevision = parseRevision(revisionText), rowRevision > 0,
              let operationData = row.value(forKey: "operationData") as? Data,
              let data = row.value(forKey: "payload") as? Data,
              data.count <= 4_096 else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let ledger = try PrivatePersistenceKey.decode(PrivateCommitLedger.self, from: data)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        let (nextExpected, overflow) = ledger.expectedRevision.addingReportingOverflow(1)
        guard !overflow,
              ledger.resultingRevision == nextExpected,
              rowRevision == ledger.resultingRevision,
              operation == ledger.operation,
              ledger.mutationDigest.utf8.count == 64,
              ledger.mutationDigest.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }),
              try PrivatePersistenceKey.encode(operation) == operationData,
              try PrivatePersistenceKey.encode(ledger) == data else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return ledger
    }

    private static func writeCommitLedger(
        _ identity: PrivateCommitIdentity,
        scopeKey: String,
        scopeBytes: Data,
        generationsBytes: Data,
        in context: NSManagedObjectContext
    ) throws {
        let key = commitLedgerKey(for: scopeKey)
        _ = try readCommitLedger(
            scopeKey: scopeKey,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            in: context
        )
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        let row: NSManagedObject
        if let existing = rows.first {
            row = existing
        } else {
            row = NSManagedObject(entity: try entity(named: "OwnerRecord", in: context), insertInto: context)
        }
        let ledger = PrivateCommitLedger(
            batchID: identity.batchID,
            operation: identity.operation,
            expectedRevision: identity.expectedRevision,
            resultingRevision: identity.resultingRevision,
            mutationDigest: identity.mutationDigest
        )
        let data = try PrivatePersistenceKey.encode(ledger)
        guard data.count <= 4_096 else { throw PrivateStoreFailure.make(.invariantViolation) }
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(Int16(0), forKey: "recordTypeCode")
        row.setValue(scopeBytes, forKey: "scopeData")
        row.setValue(generationsBytes, forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(identity.operation), forKey: "operationData")
        row.setValue(String(identity.resultingRevision), forKey: "recordRevision")
        row.setValue(Int64(1), forKey: "codecVersion")
        row.setValue(data, forKey: "payload")
    }

    private static func incrementStoreRevision(
        schema: StoreSchema,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "key == %@", "schema")
        let rows = try context.fetch(request)
        guard rows.count == 1,
              let row = rows.first,
              row.value(forKey: "schemaID") as? String == schema.id.rawValue.uuidString,
              row.value(forKey: "schemaVersion") as? Int64 == Int64(schema.version),
              row.value(forKey: "installationID") as? String == installationID.rawValue.uuidString,
              let current = parseRevision(row.value(forKey: "revisionValue")) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let (next, overflow) = current.addingReportingOverflow(1)
        guard !overflow else { throw PrivateStoreFailure.make(.invariantViolation) }
        row.setValue(String(next), forKey: "revisionValue")
    }

    private static func storeMetadataRevision(
        schema: StoreSchema,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws -> UInt64 {
        let request = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "key == %@", "schema")
        let rows = try context.fetch(request)
        guard rows.count == 1,
              let row = rows.first,
              row.value(forKey: "schemaID") as? String == schema.id.rawValue.uuidString,
              row.value(forKey: "schemaVersion") as? Int64 == Int64(schema.version),
              row.value(forKey: "installationID") as? String == installationID.rawValue.uuidString,
              let revision = parseRevision(row.value(forKey: "revisionValue")) else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        return revision
    }

    private static func parseRevision(_ rawValue: Any?) -> UInt64? {
        guard let text = rawValue as? String,
              let value = UInt64(text),
              String(value) == text else {
            return nil
        }
        return value
    }

    /// Rechecks the M03/M04/M06 domain revisions against the exact destination rows while the
    /// Core Data writer transaction is open. A fresh store CAS revision cannot substitute for
    /// the owner revisions captured when the approvals were issued.
    private static func validateTransferExpectedRecords(
        _ promotion: TransferPromotion,
        scopeBytes: Data,
        generationsBytes: Data,
        expectedScopeRevision: UInt64,
        schema: StoreSchema,
        accountGenerationTransition: ConfigurationGenerationIntent?,
        in context: NSManagedObjectContext
    ) throws {
        let accountID = promotion.account.account.reference.accountID
        let accountKey = StoreRecordKey.account(accountID)
        let currentAccount = try readValidatedRecord(
            key: accountKey,
            owner: .accounts,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            expectedScopeRevision: expectedScopeRevision,
            schema: schema,
            accountGenerationTransition: accountGenerationTransition,
            in: context
        )
        switch promotion.account.expectedAccountRevision {
        case .none:
            guard currentAccount == nil else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        case .some(let expected):
            guard case .account(let current)? = currentAccount,
                  current.reference.revision == expected,
                  current.verifiedIdentity == promotion.account.account.verifiedIdentity else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        }

        let destinationProvider = promotion.provider.destinationState
        let providerKey = StoreRecordKey.provider(destinationProvider.stateID)
        let currentProvider = try readValidatedRecord(
            key: providerKey,
            owner: .anisette,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            expectedScopeRevision: expectedScopeRevision,
            in: context
        )
        switch promotion.provider.expectedDestinationRevision {
        case .none:
            guard currentProvider == nil else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        case .some(let expected):
            guard case .provider(let current)? = currentProvider,
                  current.revision == expected else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        }

        let destinationIdentity = promotion.identity.destinationReport
        let identityKey = StoreRecordKey.identity(destinationIdentity.identityID)
        let currentIdentity = try readValidatedRecord(
            key: identityKey,
            owner: .identities,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            expectedScopeRevision: expectedScopeRevision,
            in: context
        )
        switch promotion.identity.expectedIdentityRevision {
        case .none:
            guard currentIdentity == nil else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        case .some(let expected):
            let currentRevision: IdentityRevision?
            switch currentIdentity {
            case .identity(let current)?: currentRevision = current.revision
            case .identityKeyBinding(let current)?:
                // Transfer promotion cannot erase or move an established M06 policy.
                guard current.exportPolicy == nil else {
                    throw PrivateStoreFailure.make(.userRejected, operation: promotion.operation, scope: promotion.destinationScope)
                }
                currentRevision = current.identity.revision
            default: currentRevision = nil
            }
            guard currentRevision == expected else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: promotion.operation, scope: promotion.destinationScope)
            }
        }
    }

    /// Decodes an existing destination row with the same owner/scope/generation/revision and
    /// payload checks used by normal reads, but on the transaction's private context.
    private static func readValidatedRecord(
        key: StoreRecordKey,
        fingerprint: String? = nil,
        owner: StoreOwner,
        scopeBytes: Data,
        generationsBytes: Data,
        expectedScopeRevision: UInt64,
        schema: StoreSchema? = nil,
        accountGenerationTransition: ConfigurationGenerationIntent? = nil,
        in context: NSManagedObjectContext
    ) throws -> OwnerStoreRecord? {
        let fingerprint = try fingerprint ?? PrivatePersistenceKey.record(key)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(owner),
              let storedScopeBytes = row.value(forKey: "scopeData") as? Data,
              let storedGenerationsBytes = row.value(forKey: "generationsData") as? Data,
              let revisionText = row.value(forKey: "recordRevision") as? String,
              let recordRevision = parseRevision(revisionText),
              recordRevision > 0,
              let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
              let codecVersion = row.value(forKey: "codecVersion") as? Int64,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        if storedScopeBytes != scopeBytes || storedGenerationsBytes != generationsBytes {
            guard let schema, let accountGenerationTransition else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return try validatedGenerationTransitionSource(
                row,
                key: key,
                owner: owner,
                operation: accountGenerationTransition.mutationOperation,
                proposedScopeBytes: scopeBytes,
                proposedGenerationsBytes: generationsBytes,
                intent: accountGenerationTransition,
                schema: schema,
                in: context
            )
        }
        guard recordRevision <= expectedScopeRevision else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsBytes)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        let record = try PrivateOwnerRecordCodec.decode(typeCode: typeCode, version: codecVersion, payload: payload)
        guard record.owner == owner, record.key == key else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        try record.validate(owner: owner, operation: operation, scope: scope, generations: generations)
        return record
    }

    /// Only the registered original owner may advance a stable row across generations.
    /// The historical row is verified against its persisted scope and revision before use.
    private static func validatedGenerationTransitionSource(
        _ row: NSManagedObject,
        key: StoreRecordKey,
        owner: StoreOwner,
        operation: OperationIdentity,
        proposedScopeBytes: Data,
        proposedGenerationsBytes: Data,
        intent: ConfigurationGenerationIntent,
        schema: StoreSchema,
        in context: NSManagedObjectContext
    ) throws -> OwnerStoreRecord {
        if owner == .devices, case .device(let deviceID) = key,
           intent.writerVersion >= ownerContinuityWriterSchemaVersion,
           intent.registration.owner == .devices, intent.operation == operation {
            let previous = intent.previous
            let proposed = intent.proposed
            let oldScope = try PrivatePersistenceKey.encode(previous.scope)
            let oldGenerations = try PrivatePersistenceKey.encode(previous.generations)
            guard previous.scope == proposed.scope, proposed.scope.deviceID == deviceID,
                  proposed.generations != previous.generations,
                  proposedScopeBytes == (try PrivatePersistenceKey.encode(proposed.scope)),
                  proposedGenerationsBytes == (try PrivatePersistenceKey.encode(proposed.generations)),
                  row.value(forKey: "scopeData") as? Data == oldScope,
                  row.value(forKey: "generationsData") as? Data == oldGenerations else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: proposed.scope)
            }
            let revision = try currentRevision(for: PrivatePersistenceKey.scope(previous.scope, generations: previous.generations),
                scopeBytes: oldScope, generationsBytes: oldGenerations, schema: schema, in: context)
            guard let prior = try readValidatedRecord(key: key, fingerprint: PrivatePersistenceKey.record(key), owner: .devices,
                scopeBytes: oldScope, generationsBytes: oldGenerations, expectedScopeRevision: revision, schema: schema,
                in: context) else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: proposed.scope)
            }
            return prior
        }
        if let selection = intent.accountSelection, selection.kind == .unselect, case .account = key {
            let prior = try accountSelectionHistoricalRow(row, key: key, installation: intent.previous.scope.installationID,
                                                         schema: schema, in: context)
            guard case .account(let account) = prior.record, prior.selectionBinding(account) == selection.source,
                  intent.mutationOperation == operation,
                  proposedScopeBytes == (try PrivatePersistenceKey.encode(intent.previous.scope)),
                  proposedGenerationsBytes == (try PrivatePersistenceKey.encode(selection.unselectedGenerations())) else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: operation, scope: intent.previous.scope)
            }
            return prior.record
        }
        if let selection = intent.accountSelection, selection.kind == .select,
           let prior = selection.subject, owner == .accounts {
            let previous = try accountSelectionHistoricalRow(row, key: key, installation: intent.proposed.scope.installationID,
                                                            schema: schema, in: context)
            guard previous.scope.accountID == intent.proposed.scope.accountID,
                  proposedScopeBytes == (try PrivatePersistenceKey.encode(intent.proposed.scope)),
                  proposedGenerationsBytes == (try PrivatePersistenceKey.encode(intent.proposed.generations)) else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: operation, scope: intent.proposed.scope)
            }
            switch previous.record {
            case .account(let account) where previous.selectionBinding(account) == prior:
                return previous.record
            case .teamMembership(let member)
                where member.reference.accountTeam.accountID == prior.scope.accountID:
                // The main batch verifies the stable membership key and an exact
                // successor revision. Historical permission evidence never grants a lease.
                return previous.record
            default:
                throw AccountRepositoryFailure.make(.staleGeneration, operation: operation, scope: intent.proposed.scope)
            }
        }
        guard case .account(let accountID) = key,
              owner == .accounts,
              intent.registration.owner == .accounts,
              intent.mutationOperation == operation,
              row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.accounts),
              let storedScopeBytes = row.value(forKey: "scopeData") as? Data,
              let storedGenerationsBytes = row.value(forKey: "generationsData") as? Data,
              let revisionText = row.value(forKey: "recordRevision") as? String,
              let recordRevision = parseRevision(revisionText), recordRevision > 0,
              let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
              let codecVersion = row.value(forKey: "codecVersion") as? Int64,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: intent.proposed.scope)
        }

        let proposedScope = try PrivatePersistenceKey.decode(Scope.self, from: proposedScopeBytes)
        let proposedGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: proposedGenerationsBytes)
        let storedScope = try PrivatePersistenceKey.decode(Scope.self, from: storedScopeBytes)
        let storedGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: storedGenerationsBytes)
        guard intent.proposed.scope == proposedScope,
              intent.proposed.generations == proposedGenerations,
              storedScope.installationID == intent.proposed.scope.installationID,
              storedScope.accountID == accountID,
              proposedScope.accountID == accountID,
              let previousAccountGeneration = storedGenerations.account,
              let proposedAccountGeneration = proposedGenerations.account else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: proposedScope)
        }
        let exactLocalTransition = intent.localAccountCAS == true
            && intent.previous.scope == storedScope && intent.previous.generations == storedGenerations
            && previousAccountGeneration.rawValue <= proposedAccountGeneration.rawValue
        let establishedAccountAdvance = storedScope == proposedScope
            && previousAccountGeneration.rawValue < proposedAccountGeneration.rawValue
            && storedGenerations.session == proposedGenerations.session
            && storedGenerations.team == proposedGenerations.team
            && storedGenerations.device == proposedGenerations.device
            && storedGenerations.pairing == proposedGenerations.pairing
        guard exactLocalTransition || establishedAccountAdvance else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: proposedScope)
        }

        let priorScopeKey = try PrivatePersistenceKey.scope(storedScope, generations: storedGenerations)
        let priorScopeRevision = try currentRevision(
            for: priorScopeKey,
            scopeBytes: storedScopeBytes,
            generationsBytes: storedGenerationsBytes,
            schema: schema,
            in: context
        )
        guard recordRevision <= priorScopeRevision else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: storedScope)
        }

        let priorOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        let record = try PrivateOwnerRecordCodec.decode(typeCode: typeCode, version: codecVersion, payload: payload)
        guard record.owner == owner, record.key == key else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: storedScope)
        }
        try record.validate(owner: owner, operation: priorOperation, scope: storedScope, generations: storedGenerations)
        return record
    }

    /// V4's provider registry is a private companion row so the established CFG-v1 scalar
    /// payload remains byte-for-byte compatible. The companion is bound to the exact immutable
    /// configuration snapshot and the same owner transaction revision.
    private static func writeProviderRegistryCompanion(
        snapshotID: ConfigSnapshotID,
        registry: ProviderRegistrySnapshot,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity,
        recordRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws {
        guard snapshotID.scope == scope,
              scope.accountID == nil, scope.teamID == nil, scope.deviceID == nil,
              scope.appID == nil, scope.sourceID == nil,
              recordRevision > 0,
              (try? ProviderRegistrySnapshot(entries: registry.entries)) == registry else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let fingerprint = try PrivatePersistenceKey.providerRegistryCompanion(snapshotID: snapshotID)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
        guard try context.fetch(request).isEmpty else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let encoded = try PrivateOwnerRecordCodec.encodeProviderRegistry(snapshotID: snapshotID, registry: registry)
        guard encoded.data.count <= maximumEncodedRecordBytes else {
            throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: scope)
        }
        let row = NSEntityDescription.insertNewObject(forEntityName: "OwnerRecord", into: context)
        row.setValue(fingerprint, forKey: "keyFingerprint")
        row.setValue(encoded.ownerCode, forKey: "ownerCode")
        row.setValue(encoded.recordTypeCode, forKey: "recordTypeCode")
        row.setValue(encoded.version, forKey: "codecVersion")
        row.setValue(try PrivatePersistenceKey.encode(scope), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(generations), forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(operation), forKey: "operationData")
        row.setValue(String(recordRevision), forKey: "recordRevision")
        row.setValue(encoded.data, forKey: "payload")
    }

    private static func readProviderRegistryCompanion(
        snapshotID: ConfigSnapshotID,
        settingScope: SettingScope,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity,
        recordRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> ProviderRegistrySnapshot {
        guard settingScope.kind == .global, snapshotID.scope == scope,
              recordRevision > 0 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let fingerprint = try PrivatePersistenceKey.providerRegistryCompanion(snapshotID: snapshotID)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", fingerprint)
        let rows = try context.fetch(request)
        guard rows.count == 1, let row = rows.first,
              row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.configuration),
              row.value(forKey: "recordTypeCode") as? Int16 == PrivateOwnerRecordCodec.providerRegistryTypeCode,
              row.value(forKey: "scopeData") as? Data == (try PrivatePersistenceKey.encode(scope)),
              row.value(forKey: "generationsData") as? Data == (try PrivatePersistenceKey.encode(generations)),
              row.value(forKey: "operationData") as? Data == (try PrivatePersistenceKey.encode(operation)),
              row.value(forKey: "recordRevision") as? String == String(recordRevision),
              let version = row.value(forKey: "codecVersion") as? Int64,
              let payload = row.value(forKey: "payload") as? Data,
              payload.count <= maximumEncodedRecordBytes else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let registry = try PrivateOwnerRecordCodec.providerRegistry(
            typeCode: PrivateOwnerRecordCodec.providerRegistryTypeCode,
            version: version,
            payload: payload,
            snapshotID: snapshotID
        )
        // Reconstruct to enforce all aggregate constraints at the persistence boundary.
        guard try ProviderRegistrySnapshot(entries: registry.entries) == registry else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        return registry
    }

    private static func apply(
        _ mutation: PrivateEncodedMutation,
        scopeBytes: Data,
        generationsBytes: Data,
        operationBytes: Data,
        expectedScopeRevision: UInt64,
        requireInsert: Bool = false,
        schema: StoreSchema,
        accountGenerationTransition: ConfigurationGenerationIntent? = nil,
        portalAppIDPreviousGenerations: ContextGenerations? = nil,
        in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(
            format: "keyFingerprint == %@",
            mutation.keyFingerprint
        )
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        let existing = rows.first
        switch mutation.action {
        case .upsert(let payload):
            if let existing {
                guard !requireInsert else { throw PrivateStoreFailure.make(.staleGeneration) }
                let storedScopeBytes = existing.value(forKey: "scopeData") as? Data
                let storedGenerationsBytes = existing.value(forKey: "generationsData") as? Data
                if storedScopeBytes != scopeBytes || storedGenerationsBytes != generationsBytes {
                    if case .portalAppID = mutation.key, let previous = portalAppIDPreviousGenerations {
                        guard storedScopeBytes == scopeBytes,
                              storedGenerationsBytes == (try PrivatePersistenceKey.encode(previous)) else {
                            throw PrivateStoreFailure.make(.staleGeneration)
                        }
                        // The transition was validated against this exact historical row and a
                        // current Portal observation in this same transaction.
                        existing.setValue(generationsBytes, forKey: "generationsData")
                        existing.setValue(operationBytes, forKey: "operationData")
                        existing.setValue("1", forKey: "recordRevision")
                        existing.setValue(payload.recordTypeCode, forKey: "recordTypeCode")
                        existing.setValue(payload.version, forKey: "codecVersion")
                        existing.setValue(payload.data, forKey: "payload")
                        return
                    }
                    guard let accountGenerationTransition else {
                        throw PrivateStoreFailure.make(.integrityFailure)
                    }
                    _ = try validatedGenerationTransitionSource(
                        existing,
                        key: mutation.key,
                        owner: mutation.key.owner,
                        operation: try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationBytes),
                        proposedScopeBytes: scopeBytes,
                        proposedGenerationsBytes: generationsBytes,
                        intent: accountGenerationTransition,
                        schema: schema,
                        in: context
                    )
                    try PrivateOwnerRecordCodec.validateEncodedRecordRevision(
                        payload,
                        recordRevision: 1,
                        scope: try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
                    )
                    existing.setValue(scopeBytes, forKey: "scopeData")
                    existing.setValue(generationsBytes, forKey: "generationsData")
                    existing.setValue(operationBytes, forKey: "operationData")
                    existing.setValue("1", forKey: "recordRevision")
                    existing.setValue(payload.recordTypeCode, forKey: "recordTypeCode")
                    existing.setValue(payload.version, forKey: "codecVersion")
                    existing.setValue(payload.data, forKey: "payload")
                    return
                }
                let prior = try validateExistingOwnerRecord(
                    existing,
                    mutation: mutation,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    expectedScopeRevision: expectedScopeRevision
                )
                let (next, overflow) = prior.addingReportingOverflow(1)
                guard !overflow else { throw PrivateStoreFailure.make(.invariantViolation) }
                try PrivateOwnerRecordCodec.validateEncodedRecordRevision(
                    payload,
                    recordRevision: next,
                    scope: try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
                )
                existing.setValue(String(next), forKey: "recordRevision")
                existing.setValue(payload.recordTypeCode, forKey: "recordTypeCode")
                existing.setValue(payload.version, forKey: "codecVersion")
                existing.setValue(payload.data, forKey: "payload")
                existing.setValue(operationBytes, forKey: "operationData")
            } else {
                try PrivateOwnerRecordCodec.validateEncodedRecordRevision(
                    payload,
                    recordRevision: 1,
                    scope: try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
                )
                let row = NSManagedObject(
                    entity: try entity(named: "OwnerRecord", in: context),
                    insertInto: context
                )
                row.setValue(mutation.keyFingerprint, forKey: "keyFingerprint")
                row.setValue(payload.ownerCode, forKey: "ownerCode")
                row.setValue(payload.recordTypeCode, forKey: "recordTypeCode")
                row.setValue(scopeBytes, forKey: "scopeData")
                row.setValue(generationsBytes, forKey: "generationsData")
                row.setValue(operationBytes, forKey: "operationData")
                row.setValue("1", forKey: "recordRevision")
                row.setValue(payload.version, forKey: "codecVersion")
                row.setValue(payload.data, forKey: "payload")
            }
        case .remove(let expectedRecordRevision):
            guard let existing else {
                throw PrivateStoreFailure.make(.staleGeneration)
            }
            let actualRevision = try validateExistingOwnerRecord(
                existing,
                mutation: mutation,
                scopeBytes: scopeBytes,
                generationsBytes: generationsBytes,
                expectedScopeRevision: expectedScopeRevision
            )
            guard actualRevision == expectedRecordRevision else {
                throw PrivateStoreFailure.make(.staleGeneration)
            }
            context.delete(existing)
        }
    }

    private static func validateExistingOwnerRecord(
        _ row: NSManagedObject,
        mutation: PrivateEncodedMutation,
        scopeBytes: Data,
        generationsBytes: Data,
        expectedScopeRevision: UInt64
    ) throws -> UInt64 {
        guard row.value(forKey: "ownerCode") as? Int16 == mutation.ownerCode else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        guard row.value(forKey: "scopeData") as? Data == scopeBytes,
              row.value(forKey: "generationsData") as? Data == generationsBytes else {
            throw PrivateStoreFailure.make(.staleGeneration)
        }
        guard let revisionText = row.value(forKey: "recordRevision") as? String,
              let recordRevision = parseRevision(revisionText), recordRevision > 0,
              recordRevision <= expectedScopeRevision,
              let typeCode = row.value(forKey: "recordTypeCode") as? Int16,
              let codecVersion = row.value(forKey: "codecVersion") as? Int64,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsBytes)
        let priorOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        let record = try PrivateOwnerRecordCodec.decode(typeCode: typeCode, version: codecVersion, payload: payload)
        guard record.owner == mutation.key.owner, record.key == mutation.key else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        try record.validate(
            owner: mutation.key.owner,
            operation: priorOperation,
            scope: scope,
            generations: generations
        )
        return recordRevision
    }

    /// Captures the persisted incarnation for process-bound records after a confirmed commit.
    /// The process gate is still held, so no later writer can replace/delete the row between this
    /// snapshot and freshness publication.
    private static func currentTemporalMutations(
        _ mutations: [PrivateEncodedMutation],
        scopeBytes: Data,
        generationsBytes: Data,
        operationBytes: Data,
        in context: NSManagedObjectContext
    ) throws -> [PrivateTemporalMutationUpdate] {
        try mutations.map { mutation in
            guard case .upsert(let payload) = mutation.action,
                  payload.recordTypeCode == 4 || payload.recordTypeCode == 16 || payload.recordTypeCode == 17 else {
                return PrivateTemporalMutationUpdate(keyFingerprint: mutation.keyFingerprint, incarnation: nil)
            }
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.fetchLimit = 2
            request.predicate = NSPredicate(format: "keyFingerprint == %@", mutation.keyFingerprint)
            let rows = try context.fetch(request)
            guard rows.count == 1, let row = rows.first,
                  row.value(forKey: "ownerCode") as? Int16 == mutation.ownerCode,
                  row.value(forKey: "scopeData") as? Data == scopeBytes,
                  row.value(forKey: "generationsData") as? Data == generationsBytes,
                  row.value(forKey: "recordTypeCode") as? Int16 == payload.recordTypeCode,
                  row.value(forKey: "codecVersion") as? Int64 == payload.version,
                  row.value(forKey: "operationData") as? Data == operationBytes,
                  row.value(forKey: "payload") as? Data == payload.data,
                  let revisionText = row.value(forKey: "recordRevision") as? String,
                  let recordRevision = parseRevision(revisionText), recordRevision > 0 else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return PrivateTemporalMutationUpdate(
                keyFingerprint: mutation.keyFingerprint,
                incarnation: PrivateTemporalRecordIncarnation(
                    keyFingerprint: mutation.keyFingerprint,
                    ownerCode: mutation.ownerCode,
                    scopeData: scopeBytes,
                    generationsData: generationsBytes,
                    recordRevision: recordRevision,
                    recordTypeCode: payload.recordTypeCode,
                    codecVersion: payload.version,
                    operationData: operationBytes,
                    payload: payload.data
                )
            )
        }
    }

    private func setDirectoryProtection(at url: URL) throws {
        if armedFault == .failProtectionBeforeOpen {
            armedFault = .none
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    private func applyFileProtectionIfPresent(phase: PrivateStoreProtectionPhase) throws {
        let failingPhase: PrivateStoreProtectionPhase?
        switch armedFault {
        case .failProtectionDuringOpen: failingPhase = .duringOpen
        case .failProtectionBeforeCommit: failingPhase = .beforeCommit
        case .failProtectionAfterCommit: failingPhase = .afterCommit
        case .failProtectionOnReopen: failingPhase = .reopen
        default: failingPhase = nil
        }
        if failingPhase == phase {
            armedFault = .none
            throw PrivateStoreFailure.make(
                phase == .afterCommit ? .persistenceFailure : .unavailable,
                certainty: phase == .afterCommit ? .unknown : .unavailable,
                phase: phase == .afterCommit ? .committing : .acquiring
            )
        }
        guard let storeURL, fileManager.fileExists(atPath: storeURL.path) else {
            throw PrivateStoreFailure.make(.integrityFailure, phase: .acquiring)
        }
        let paths = [storeURL.path, storeURL.path + "-wal", storeURL.path + "-shm"]
        for path in paths where fileManager.fileExists(atPath: path) {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            #if os(iOS)
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
            #endif
        }
    }

    private static var directoryAttributes: [FileAttributeKey: Any] {
        [.posixPermissions: 0o700]
    }

    private static func applicationSupportURL(fileManager: FileManager) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ByStore", isDirectory: true)
    }

    private static func readiness(for error: any Error, existingStore: Bool) -> StoreReadiness {
        let nsError = error as NSError
        let codes = errorCodes(nsError)
        if codes.contains(NSFileReadNoPermissionError)
            || codes.contains(Int(EACCES))
            || codes.contains(Int(EPERM)) {
            return .locked(PrivateStoreFailure.make(.unavailable))
        }
        if (nsError.domain == "NSSQLiteErrorDomain" && (codes.contains(11) || codes.contains(26)))
            || codes.contains(NSPersistentStoreIncompatibleVersionHashError) {
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        }
        if existingStore && nsError.domain == NSCocoaErrorDomain {
            return .corrupt(PrivateStoreFailure.make(.integrityFailure))
        }
        return .unavailable(PrivateStoreFailure.make(.unavailable))
    }

    private static func errorCodes(_ error: NSError) -> Set<Int> {
        var result: Set<Int> = [error.code]
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            result.formUnion(errorCodes(underlying))
        }
        return result
    }
}

private enum PrivateJournalSaveDisposition: Sendable {
    case committed(JournalReceipt)
    case unknown(JournalReceipt)
}

/// The journal uses the already-open private Core Data context and the same scope revision
/// table as owner DTOs. All journal rows are private reserved OwnerRecord rows in this store.
extension PrivateStore {
    func journalTransaction(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata? = nil,
        schema: StoreSchema
    ) async throws -> JournalReceipt {
        guard case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, operation: Self.journalIdentity(command))
        }
        if Task.isCancelled {
            throw PrivateStoreFailure.make(.cancelled, operation: Self.journalIdentity(command))
        }
        try recovery?.validate(command: command, owner: owner)
        do {
            try applyFileProtectionIfPresent(phase: .beforeCommit)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw PrivateStoreFailure.make(.persistenceFailure, operation: Self.journalIdentity(command), certainty: .unavailable)
        }

        let fault = armedFault
        if fault == .diskFullBeforeSave || fault == .saveFailedBeforeCommit
            || fault == .unknownAfterSave || fault == .failAfterFirstMutation
            || fault == .failAfterOutboxWrite {
            armedFault = .none
        }
        if fault == .diskFullBeforeSave {
            throw PrivateStoreFailure.make(.persistenceFailure, operation: Self.journalIdentity(command))
        }

        let installationID = self.installationID
        let monotonicClock = clock
        let processIncarnation = journalProcessIncarnation
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<PrivateJournalSaveDisposition, Failure> in
            do {
                context.refreshAllObjects()
                _ = try Self.storeMetadataRevision(
                    schema: schema,
                    installationID: installationID,
                    in: context
                )
                let output = try Self.applyJournalCommand(
                    command,
                    owner: owner,
                    recovery: recovery,
                    installationID: installationID,
                    schema: schema,
                    now: monotonicClock.now(),
                    failAfterFirstMutation: fault == .failAfterFirstMutation,
                    failAfterOutboxWrite: fault == .failAfterOutboxWrite,
                    failBeforeSave: fault == .saveFailedBeforeCommit,
                    unknownAfterSave: fault == .unknownAfterSave,
                    processIncarnation: processIncarnation,
                    context: context
                )
                return .success(output)
            } catch let failure as Failure {
                context.rollback()
                context.refreshAllObjects()
                return .failure(failure)
            } catch {
                context.rollback()
                context.refreshAllObjects()
                return .failure(PrivateStoreFailure.make(.persistenceFailure, operation: Self.journalIdentity(command)))
            }
        }
        await PrivateStoreProcessGate.shared.release()

        switch result {
        case .success(.committed(let receipt)):
            do {
                try applyFileProtectionIfPresent(phase: .afterCommit)
                return receipt
            } catch {
                let failure = JournalInfrastructureFailure.make(
                    .unknownOutcome,
                    operationID: command.operationID,
                    attemptID: Self.journalIdentity(command)?.attemptID,
                    scope: receipt.revision.scope,
                    certainty: .unknown
                )
                return try JournalReceipt(command: command, owner: owner, revision: receipt.revision, outcome: .unknown(failure))
            }
        case .success(.unknown(let receipt)):
            return receipt
        case .failure(let failure):
            throw failure
        }
    }

    /// Reads one deterministic keyset row from the existing operation journal. The caller
    /// captures the installation revision once and must present it again for every page.
    func readNextJournalRecoveryRow(
        target: RecoveryInventoryTarget,
        expectedStoreRevision: UInt64,
        afterKey: String?,
        schema: StoreSchema
    ) async throws -> PrivateJournalRecoveryRow {
        guard Self.supportsRecoveryProtocol(schema.version),
              case .ready = readiness, openedSchema?.id == schema.id,
              openedSchema?.version == schema.version, let context = writerContext,
              let partition = target.partition,
              partition.scope.installationID == installationID else {
            throw PrivateStoreFailure.make(.unavailable, scope: target.partition?.scope, phase: .acquiring)
        }
        switch target {
        case .journal, .outbox:
            break
        case .partitions, .owner, .storage:
            throw PrivateStoreFailure.make(.invalidInput, scope: partition.scope)
        }
        if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: partition.scope, phase: .acquiring) }
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<PrivateJournalRecoveryRow, Failure> in
            do {
                context.refreshAllObjects()
                let liveRevision = try Self.storeMetadataRevision(schema: schema, installationID: self.installationID, in: context)
                guard liveRevision == expectedStoreRevision else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                let recordKind: JournalRecordKind
                let isJournal: Bool
                switch target {
                case .journal:
                    recordKind = .operation
                    isJournal = true
                case .outbox:
                    recordKind = .committedEvent
                    isJournal = false
                case .partitions, .owner, .storage:
                    throw PrivateStoreFailure.make(.invalidInput, scope: partition.scope)
                }
                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.fetchLimit = 1
                request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
                let typePredicate = NSPredicate(format: "ownerCode == %d AND recordTypeCode == %d",
                                                Int16.min, recordKind.rawValue)
                request.predicate = if let afterKey {
                    NSCompoundPredicate(andPredicateWithSubpredicates: [
                        typePredicate, NSPredicate(format: "keyFingerprint > %@", afterKey)
                    ])
                } else {
                    typePredicate
                }
                let rows = try context.fetch(request)
                guard let row = rows.first else {
                    return .success(PrivateJournalRecoveryRow(
                        key: nil, entries: [], incomplete: false,
                        storeRevision: liveRevision, exhausted: true
                    ))
                }
                guard let key = row.value(forKey: "keyFingerprint") as? String,
                      key.utf8.count == 64,
                      key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      row.value(forKey: "ownerCode") as? Int16 == Int16.min,
                      row.value(forKey: "recordTypeCode") as? Int16 == recordKind.rawValue,
                      row.value(forKey: "codecVersion") as? Int64 == JournalStorageEnvelope.currentVersion,
                      let rawRecordRevision = row.value(forKey: "recordRevision") as? String,
                      let recordRevision = Self.parseRevision(rawRecordRevision),
                      recordRevision > 0, recordRevision <= liveRevision,
                      let scopeData = row.value(forKey: "scopeData") as? Data,
                      let generationsData = row.value(forKey: "generationsData") as? Data,
                      let operationData = row.value(forKey: "operationData") as? Data else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: partition.scope)
                }
                let rowScope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
                let rowGenerations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
                let rowOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
                guard rowScope.installationID == self.installationID,
                      try PrivatePersistenceKey.encode(rowScope) == scopeData,
                      try PrivatePersistenceKey.encode(rowGenerations) == generationsData,
                      try PrivatePersistenceKey.encode(rowOperation) == operationData else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: rowOperation, scope: rowScope)
                }

                var entries: [PrivateJournalRecoveryEntry] = []
                let incomplete: Bool
                if isJournal {
                    let stored = try Self.decodeJournalPayload(row, kind: .operation,
                                                              as: JournalStoredOperation.self)
                    let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
                    guard key == JournalStorageCodec.operationKey(self.installationID, stored.operationID),
                          stored.operationID == rowOperation.operationID,
                          snapshot.attemptID == rowOperation.attemptID,
                          snapshot.scope == rowScope, snapshot.generations == rowGenerations,
                          stored.scope == rowScope, stored.generations == rowGenerations,
                          let owner = OperationOwner(rawValue: stored.owner) else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: rowOperation, scope: rowScope)
                    }
                    try Self.validateStoredOperation(stored, snapshot: snapshot, owner: owner,
                                                     scope: rowScope, generations: rowGenerations)
                    let bindingKey = Self.operationBindingKey(rowOperation)
                    guard let binding = try Self.fetchJournalRecoveryRecord(
                        JournalStoredOperationBindings.self, kind: .journalOperationBinding, key: bindingKey,
                        scope: rowScope, generations: rowGenerations, operation: rowOperation,
                        maximumRevision: liveRevision, context: context
                    ) else {
                        let unknown = try RecoveryJournalUnknown(
                            operation: rowOperation, owner: owner, scope: rowScope,
                            generations: rowGenerations, committedRevision: snapshot.revision
                        )
                        return .success(PrivateJournalRecoveryRow(key: key, entries: [.journal(.unknownLegacy(unknown))], incomplete: true,
                                                                  storeRevision: liveRevision, exhausted: false))
                    }
                    try binding.validate()
                    guard binding.operation == rowOperation, binding.owner == owner.rawValue,
                          binding.scope == rowScope, binding.generations == rowGenerations,
                          binding.appliedStoreRevision <= liveRevision,
                          binding.operationRevision <= snapshot.revision.rawValue,
                          binding.operationRevision != snapshot.revision.rawValue
                            || binding.operationState == snapshot.state.rawValue else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: rowOperation, scope: rowScope)
                    }
                    if binding.state == .resourceFree {
                        entries = []
                    } else {
                        let resolvedResources = Set(binding.resolutions?.map(\.resource) ?? [])
                        let matching = try binding.resources
                            .sorted { $0.stableIdentity < $1.stableIdentity }
                            .compactMap { archive -> RecoveryJournalEntry? in
                                let resource = try archive.value()
                                guard resource.key.partition == partition,
                                      !resolvedResources.contains(archive) else { return nil }
                                return .operationHold(try RecoveryJournalHold(
                                    resource: resource, owner: owner, operation: rowOperation,
                                    scope: rowScope, generations: rowGenerations,
                                    committedRevision: snapshot.revision, state: snapshot.state,
                                    reason: .resourceBinding
                                ))
                            }
                        entries = matching.map(PrivateJournalRecoveryEntry.journal)
                    }
                    incomplete = false
                } else {
                    let stored = try Self.decodeJournalPayload(row, kind: .committedEvent,
                                                              as: JournalStoredCommittedEvent.self)
                    let event = try JournalStorageCodec.committedEvent(from: stored.archive)
                    let eventOperation = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
                    guard key == JournalStorageCodec.eventKey(event.operationID, event.committedRevision),
                          stored.operationID == event.operationID, stored.revision == event.committedRevision,
                          eventOperation == rowOperation, event.owner.rawValue == stored.owner,
                          event.generations == rowGenerations,
                          stored.scope == rowScope, stored.generations == rowGenerations else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: rowOperation, scope: rowScope)
                    }
                    guard let operationRecord = try Self.fetchJournalRecord(
                        key: JournalStorageCodec.operationKey(self.installationID, event.operationID),
                        kind: .operation, as: JournalStoredOperation.self, context: context
                    ), operationRecord.owner == event.owner.rawValue,
                       operationRecord.scope == rowScope, operationRecord.generations == rowGenerations,
                       let operationSnapshot = try? JournalStorageCodec.snapshot(from: operationRecord.snapshot),
                       operationSnapshot.operationID == event.operationID,
                       event.terminalSnapshot.map({ $0.scope == rowScope && $0.generations == rowGenerations }) ?? true else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: rowOperation, scope: rowScope)
                    }
                    let unknown = try RecoveryOutboxUnknown(
                        operation: eventOperation, owner: event.owner, scope: rowScope,
                        generations: rowGenerations, eventRevision: event.committedRevision
                    )
                    let mappingKey = Self.eventObligationKey(eventOperation, revision: event.committedRevision.rawValue)
                    guard let mapping = try Self.fetchJournalRecoveryRecord(
                        JournalStoredEventObligations.self, kind: .eventConsumerObligation, key: mappingKey,
                        scope: rowScope, generations: rowGenerations, operation: eventOperation,
                        maximumRevision: liveRevision, context: context
                    ) else {
                        return .success(PrivateJournalRecoveryRow(key: key, entries: [.outbox(.unknownLegacy(unknown))], incomplete: true,
                                                                  storeRevision: liveRevision, exhausted: false))
                    }
                    try mapping.validate()
                    guard mapping.operation == eventOperation, mapping.owner == event.owner.rawValue,
                          mapping.scope == rowScope, mapping.generations == rowGenerations,
                          mapping.appliedStoreRevision <= liveRevision,
                          mapping.eventRevision == event.committedRevision.rawValue else {
                        throw PrivateStoreFailure.make(.integrityFailure, operation: eventOperation, scope: rowScope)
                    }
                    if mapping.state == .resourceFree {
                        entries = []
                    } else {
                        let resolvedHolds = Set((mapping.resolutions ?? []).compactMap { value in
                            value.consumer.map {
                                JournalStoredEventObligationIdentity(resource: value.resource, consumer: $0)
                            }
                        })
                        let matching = try mapping.obligations.sorted {
                            "\($0.resource.stableIdentity):\($0.consumer)" < "\($1.resource.stableIdentity):\($1.consumer)"
                        }.compactMap { obligation -> RecoveryOutboxEntry? in
                            let resource = try obligation.resource.value()
                            guard resource.key.partition == partition,
                                  let consumer = CommittedEventConsumerID(rawValue: obligation.consumer),
                                  !resolvedHolds.contains(JournalStoredEventObligationIdentity(
                                    resource: obligation.resource, consumer: obligation.consumer
                                  )) else { return nil }
                            let delivery = try Self.recoveryDelivery(
                                for: consumer, event: event, eventRevision: event.committedRevision,
                                scope: rowScope, generations: rowGenerations,
                                operationSnapshot: operationSnapshot, operationArchive: operationRecord.snapshot,
                                installationID: self.installationID, context: context
                            )
                            let hold = try obligation.hold(operation: eventOperation, owner: event.owner,
                                                           scope: rowScope, generations: rowGenerations,
                                                           eventRevision: event.committedRevision, delivery: delivery)
                            return .hold(hold)
                        }
                        entries = matching.map(PrivateJournalRecoveryEntry.outbox)
                    }
                    incomplete = false
                }
                if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: partition.scope) }
                return .success(PrivateJournalRecoveryRow(key: key, entries: entries, incomplete: incomplete,
                                                          storeRevision: liveRevision, exhausted: false))
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(PrivateStoreFailure.make(.integrityFailure, scope: partition.scope))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        let row = try result.get()
        if let afterJournalRecoveryRead { await afterJournalRecoveryRead(row) }
        if Task.isCancelled { throw PrivateStoreFailure.make(.cancelled, scope: partition.scope) }
        return row
    }

    func observeCommittedEventChanges(for operationID: OperationID) async throws -> CommittedEventChangeSubscription {
        try await PrivateStoreProcessGate.shared.observeCommittedEventChanges(for: operationID)
    }

    func detachCommittedEventChanges(_ subscriptionID: UUID) async {
        await PrivateStoreProcessGate.shared.detachCommittedEventChanges(subscriptionID)
    }

    func signalCommittedEventChange(_ operationID: OperationID) async {
        await PrivateStoreProcessGate.shared.signalCommittedEventChange(operationID)
    }

#if DEBUG
    func setPortalAppIDTestHooks(beforeSave: (@Sendable () -> Void)? = nil,
                                 afterCommit: (@Sendable () -> Void)? = nil) {
        portalAppIDBeforeSaveForTesting = beforeSave
        portalAppIDAfterCommitForTesting = afterCommit
    }

    enum PKCS12PublicationTestFault: Sendable {
        case unknownBeforeSave, unknownAfterSave, saveFailed, cancelAfterConsent, cancelAfterPublication
    }

    func armPKCS12PublicationFaultForTesting(_ fault: PKCS12PublicationTestFault) {
        pkcs12PublicationTestFault = fault
    }

    func committedEventChangeRegistrationCountForTesting(operationID: OperationID) async -> Int {
        await PrivateStoreProcessGate.shared.committedEventChangeRegistrationCountForTesting(operationID: operationID)
    }

    func waitForCommittedEventChangeRegistrationForTesting(
        operationID: OperationID,
        atLeast count: Int
    ) async {
        await PrivateStoreProcessGate.shared.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operationID,
            atLeast: count
        )
    }

    func finishCommittedEventObserverForTesting(
        operationID: OperationID,
        registrationNumber: Int
    ) async {
        await PrivateStoreProcessGate.shared.finishCommittedEventObserverForTesting(
            operationID: operationID,
            registrationNumber: registrationNumber
        )
    }

    func waitForNoCommittedEventObserversForTesting(operationID: OperationID) async {
        await PrivateStoreProcessGate.shared.waitForNoCommittedEventObserversForTesting(operationID: operationID)
    }
#endif

    func readCommittedEventPage(
        _ replay: CommittedEventReplayRequest,
        limit: Int,
        schema: StoreSchema
    ) async throws -> CommittedEventReplayStoragePage {
        guard case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              let context = writerContext,
              replay.scope.installationID == installationID,
              (1...CommittedEventOutbox.replayPageCapacity).contains(limit) else {
            throw PrivateStoreFailure.make(.invalidInput, scope: replay.scope)
        }

        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<CommittedEventReplayStoragePage, Failure> in
            do {
                context.refreshAllObjects()
                guard let stored = try Self.fetchJournalRecord(
                    key: JournalStorageCodec.operationKey(installationID, replay.operationID),
                    kind: .operation,
                    as: JournalStoredOperation.self,
                    context: context
                ) else {
                    throw PrivateStoreFailure.make(.invalidInput, scope: replay.scope)
                }
                guard stored.owner == replay.owner.rawValue else {
                    throw PrivateStoreFailure.make(.userRejected, scope: replay.scope)
                }
                guard stored.operationID == replay.operationID,
                      stored.scope == replay.scope,
                      stored.generations == replay.generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: replay.scope)
                }
                let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
                try Self.validateStoredOperation(
                    stored,
                    snapshot: snapshot,
                    owner: replay.owner,
                    scope: replay.scope,
                    generations: replay.generations
                )
                guard replay.after.rawValue <= snapshot.revision.rawValue else {
                    throw PrivateStoreFailure.make(
                        .staleGeneration,
                        operation: OperationIdentity(operationID: replay.operationID, attemptID: snapshot.attemptID),
                        scope: replay.scope
                    )
                }

                var events: [CommittedOperationEvent] = []
                var cursor = replay.after
                let available = snapshot.revision.rawValue - replay.after.rawValue
                let count = min(UInt64(limit), available)
                if count > 0 {
                    for offset in 1...count {
                        let revision = EventSequence(rawValue: replay.after.rawValue + offset)
                        let key = JournalStorageCodec.eventKey(replay.operationID, revision)
                        guard let eventRecord = try Self.fetchJournalRecord(
                            key: key,
                            kind: .committedEvent,
                            as: JournalStoredCommittedEvent.self,
                            context: context
                        ) else {
                            return .success(.resynchronize(snapshot: snapshot, earliestAvailableCursor: nil))
                        }
                        guard eventRecord.operationID == replay.operationID,
                              eventRecord.revision == revision,
                              eventRecord.owner == replay.owner.rawValue,
                              eventRecord.scope == replay.scope,
                              eventRecord.generations == replay.generations else {
                            throw PrivateStoreFailure.make(
                                .integrityFailure,
                                operation: OperationIdentity(operationID: replay.operationID, attemptID: snapshot.attemptID),
                                scope: replay.scope
                            )
                        }
                        guard let outbox = try Self.fetchJournalRecord(
                            key: JournalStorageCodec.outboxKey(replay.operationID, revision),
                            kind: .outbox,
                            as: JournalStoredOutbox.self,
                            context: context
                        ),
                              outbox.operationID == eventRecord.operationID,
                              outbox.revision == eventRecord.revision,
                              outbox.owner == eventRecord.owner,
                              outbox.scope == eventRecord.scope,
                              outbox.generations == eventRecord.generations,
                              outbox.committedEvent == eventRecord.archive else {
                            return .success(.resynchronize(snapshot: snapshot, earliestAvailableCursor: nil))
                        }
                        let event = try JournalStorageCodec.committedEvent(from: eventRecord.archive)
                        guard event.operationID == replay.operationID,
                              event.committedRevision == revision,
                              event.owner == replay.owner,
                              event.generations == replay.generations,
                              event.terminalSnapshot.map({
                                  $0.scope == replay.scope && $0.generations == replay.generations
                              }) ?? true else {
                            throw PrivateStoreFailure.make(
                                .integrityFailure,
                                operation: OperationIdentity(operationID: replay.operationID, attemptID: event.attemptID),
                                scope: replay.scope
                            )
                        }
                        events.append(event)
                        cursor = revision
                        if event.isTerminal, revision.rawValue < snapshot.revision.rawValue {
                            throw PrivateStoreFailure.make(
                                .integrityFailure,
                                operation: OperationIdentity(operationID: replay.operationID, attemptID: event.attemptID),
                                scope: replay.scope
                            )
                        }
                    }
                }
                let page = CommittedEventReplayStoragePage.events(
                    events,
                    cursor: cursor,
                    hasMore: cursor.rawValue < snapshot.revision.rawValue,
                    currentSnapshot: snapshot,
                    terminalSnapshot: snapshot.state.isTerminal ? snapshot : nil
                )
                return .success(page)
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(PrivateStoreFailure.make(.integrityFailure, scope: replay.scope))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        return try result.get()
    }

    func readConsumerAcknowledgement(
        _ replay: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID,
        schema: StoreSchema
    ) async throws -> EventSequence? {
        guard case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              let context = writerContext,
              replay.scope.installationID == installationID else {
            throw PrivateStoreFailure.make(.unavailable, scope: replay.scope)
        }
        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<EventSequence?, Failure> in
            do {
                context.refreshAllObjects()
                let operationKey = JournalStorageCodec.operationKey(installationID, replay.operationID)
                guard let operation = try Self.fetchJournalRecord(
                    key: operationKey,
                    kind: .operation,
                    as: JournalStoredOperation.self,
                    context: context
                ) else {
                    throw PrivateStoreFailure.make(.invalidInput, scope: replay.scope)
                }
                guard operation.owner == replay.owner.rawValue else {
                    throw PrivateStoreFailure.make(.userRejected, scope: replay.scope)
                }
                guard operation.scope == replay.scope,
                      operation.generations == replay.generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: replay.scope)
                }
                let snapshot = try JournalStorageCodec.snapshot(from: operation.snapshot)
                try Self.validateStoredOperation(
                    operation,
                    snapshot: snapshot,
                    owner: replay.owner,
                    scope: replay.scope,
                    generations: replay.generations
                )
                let key = try JournalStorageCodec.consumerAcknowledgementKey(
                    installationID: installationID,
                    consumer: consumer,
                    owner: replay.owner,
                    operationID: replay.operationID,
                    scope: replay.scope,
                    generations: replay.generations
                )
                guard let acknowledgement = try Self.fetchJournalRecord(
                    key: key,
                    kind: .consumerAcknowledgement,
                    as: JournalStoredConsumerAcknowledgement.self,
                    context: context
                ) else { return .success(nil) }
                try Self.validateAcknowledgement(
                    acknowledgement,
                    consumer: consumer,
                    operationID: replay.operationID,
                    owner: replay.owner,
                    scope: replay.scope,
                    generations: replay.generations,
                    snapshot: snapshot,
                    snapshotArchive: operation.snapshot,
                    installationID: installationID,
                    context: context
                )
                return .success(acknowledgement.cursor)
            } catch let failure as Failure {
                return .failure(failure)
            } catch {
                return .failure(PrivateStoreFailure.make(.integrityFailure, scope: replay.scope))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        return try result.get()
    }

    func acknowledgeConsumerEvent(
        _ event: CommittedOperationEvent,
        request replay: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID,
        schema: StoreSchema
    ) async throws -> CommittedEventConsumerAcknowledgementResult {
        guard case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              let context = writerContext,
              replay.scope.installationID == installationID,
              event.operationID == replay.operationID,
              event.owner == replay.owner,
              event.generations == replay.generations else {
            throw PrivateStoreFailure.make(.staleGeneration, scope: replay.scope)
        }
        let fault = armedFault
        if fault == .diskFullBeforeSave || fault == .unknownBeforeSave || fault == .saveFailedBeforeCommit
            || fault == .unknownAfterSave || fault == .failAfterFirstMutation || fault == .failAfterOutboxWrite {
            armedFault = .none
        }
        if fault == .diskFullBeforeSave {
            throw PrivateStoreFailure.make(.persistenceFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
        }

        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<CommittedEventConsumerAcknowledgementResult, Failure> in
            do {
                context.refreshAllObjects()
                let operationKey = JournalStorageCodec.operationKey(installationID, replay.operationID)
                guard let operation = try Self.fetchJournalRecord(
                    key: operationKey,
                    kind: .operation,
                    as: JournalStoredOperation.self,
                    context: context
                ) else {
                    throw PrivateStoreFailure.make(.invalidInput, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                guard operation.owner == replay.owner.rawValue else {
                    throw PrivateStoreFailure.make(.userRejected, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                guard operation.scope == replay.scope,
                      operation.generations == replay.generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                let snapshot = try JournalStorageCodec.snapshot(from: operation.snapshot)
                try Self.validateStoredOperation(
                    operation,
                    snapshot: snapshot,
                    owner: replay.owner,
                    scope: replay.scope,
                    generations: replay.generations
                )
                guard event.committedRevision.rawValue > 0,
                      event.committedRevision.rawValue <= snapshot.revision.rawValue else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }

                let eventKey = JournalStorageCodec.eventKey(event.operationID, event.committedRevision)
                let eventRecord = try Self.fetchJournalRecord(
                    key: eventKey,
                    kind: .committedEvent,
                    as: JournalStoredCommittedEvent.self,
                    context: context
                )
                let suppliedEventDigest = try JournalStorageCodec.committedEventDigest(event)

                let acknowledgementKey = try JournalStorageCodec.consumerAcknowledgementKey(
                    installationID: installationID,
                    consumer: consumer,
                    owner: replay.owner,
                    operationID: replay.operationID,
                    scope: replay.scope,
                    generations: replay.generations
                )
                let prior = try Self.fetchJournalRecord(
                    key: acknowledgementKey,
                    kind: .consumerAcknowledgement,
                    as: JournalStoredConsumerAcknowledgement.self,
                    context: context
                )
                if let prior {
                    try Self.validateAcknowledgement(
                        prior,
                        consumer: consumer,
                        operationID: replay.operationID,
                        owner: replay.owner,
                        scope: replay.scope,
                        generations: replay.generations,
                        snapshot: snapshot,
                        snapshotArchive: operation.snapshot,
                        installationID: installationID,
                        context: context
                    )
                    if event.committedRevision == prior.cursor {
                        guard replay.after.rawValue == prior.cursor.rawValue
                                || replay.after.rawValue == prior.cursor.rawValue - 1,
                              let acknowledgedEventDigest = prior.acknowledgedEventDigest,
                              prior.resynchronizedSnapshotDigest == nil,
                              prior.attemptID == event.attemptID else {
                            throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                        }
                        if let eventRecord {
                            guard eventRecord.operationID == event.operationID,
                                  eventRecord.revision == event.committedRevision,
                                  eventRecord.owner == replay.owner.rawValue,
                                  eventRecord.scope == replay.scope,
                                  eventRecord.generations == replay.generations,
                                  try JournalStorageCodec.committedEvent(from: eventRecord.archive) == event,
                                  (acknowledgedEventDigest == Data(SHA256.hash(data: eventRecord.archive))
                                    || acknowledgedEventDigest == suppliedEventDigest) else {
                                throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                            }
                        } else if acknowledgedEventDigest != suppliedEventDigest {
                            throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                        }
                        return .success(.acknowledged(prior.cursor))
                    }
                    guard event.committedRevision.rawValue > prior.cursor.rawValue,
                          event.committedRevision.rawValue == prior.cursor.rawValue + 1,
                          replay.after == prior.cursor else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                    }
                } else if event.committedRevision.rawValue != 1 || replay.after.rawValue != 0 {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }

                guard let eventRecord,
                      eventRecord.operationID == event.operationID,
                      eventRecord.revision == event.committedRevision,
                      eventRecord.owner == replay.owner.rawValue,
                      eventRecord.scope == replay.scope,
                      eventRecord.generations == replay.generations,
                      try JournalStorageCodec.committedEvent(from: eventRecord.archive) == event else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                guard let outbox = try Self.fetchJournalRecord(
                    key: JournalStorageCodec.outboxKey(event.operationID, event.committedRevision),
                    kind: .outbox,
                    as: JournalStoredOutbox.self,
                    context: context
                ),
                      outbox.owner == replay.owner.rawValue,
                      outbox.scope == replay.scope,
                      outbox.generations == replay.generations,
                      outbox.committedEvent == eventRecord.archive else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }

                let scopeKey = try PrivatePersistenceKey.scope(replay.scope, generations: replay.generations)
                let scopeBytes = try PrivatePersistenceKey.encode(replay.scope)
                let generationsBytes = try PrivatePersistenceKey.encode(replay.generations)
                let currentScopeRevision = try Self.currentRevision(
                    for: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                let nextScopeRevision = try Self.incremented(currentScopeRevision, scope: replay.scope)
                let storeRevision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                _ = try Self.incremented(storeRevision, scope: replay.scope)
                let storedAcknowledgement = JournalStoredConsumerAcknowledgement(
                    consumer: consumer,
                    operationID: replay.operationID,
                    owner: replay.owner.rawValue,
                    scope: replay.scope,
                    generations: replay.generations,
                    cursor: event.committedRevision,
                    attemptID: event.attemptID,
                    acknowledgedEventDigest: suppliedEventDigest,
                    resynchronizedSnapshotDigest: nil
                )
                try Self.writeJournalRecord(
                    storedAcknowledgement,
                    key: acknowledgementKey,
                    kind: .consumerAcknowledgement,
                    scope: replay.scope,
                    generations: replay.generations,
                    operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID),
                    revision: nextScopeRevision,
                    context: context
                )
                if fault == .failAfterFirstMutation || fault == .failAfterOutboxWrite {
                    context.rollback()
                    context.refreshAllObjects()
                    throw PrivateStoreFailure.make(.persistenceFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                try Self.writeRevision(
                    try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: replay.scope, generations: replay.generations, value: nextScopeRevision),
                    key: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    in: context
                )
                try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                if Task.isCancelled {
                    context.rollback()
                    throw PrivateStoreFailure.make(.cancelled, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope)
                }
                if fault == .saveFailedBeforeCommit {
                    context.rollback()
                    context.refreshAllObjects()
                    throw PrivateStoreFailure.make(.persistenceFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope, certainty: .unavailable)
                }
                if fault == .unknownBeforeSave {
                    context.rollback()
                    context.refreshAllObjects()
                    return .success(.unknown)
                }
                do {
                    try context.save()
                } catch {
                    context.rollback()
                    context.refreshAllObjects()
                    let durable = try Self.fetchJournalRecord(
                        key: acknowledgementKey,
                        kind: .consumerAcknowledgement,
                        as: JournalStoredConsumerAcknowledgement.self,
                        context: context
                    )
                    if durable?.cursor == event.committedRevision,
                       durable?.attemptID == event.attemptID {
                        return .success(.acknowledged(event.committedRevision))
                    }
                    throw PrivateStoreFailure.make(.persistenceFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope, certainty: .unavailable)
                }
                return .success(fault == .unknownAfterSave ? .unknown : .acknowledged(event.committedRevision))
            } catch let failure as Failure {
                context.rollback()
                context.refreshAllObjects()
                return .failure(failure)
            } catch {
                context.rollback()
                context.refreshAllObjects()
                return .failure(PrivateStoreFailure.make(.persistenceFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: replay.scope))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        return try result.get()
    }

    func acknowledgeConsumerSnapshot(
        _ resynchronizedSnapshot: OperationSnapshot,
        request replay: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID,
        schema: StoreSchema
    ) async throws -> CommittedEventConsumerAcknowledgementResult {
        guard case .ready = readiness,
              let openedSchema,
              openedSchema.id == schema.id,
              openedSchema.version == schema.version,
              let context = writerContext,
              replay.scope.installationID == installationID,
              consumer.recoveryMode == .snapshotReplaceable,
              resynchronizedSnapshot.operationID == replay.operationID,
              resynchronizedSnapshot.revision.rawValue > 0 else {
            throw PrivateStoreFailure.make(.invalidInput, scope: replay.scope)
        }

        let fault = armedFault
        if fault == .diskFullBeforeSave || fault == .unknownBeforeSave || fault == .saveFailedBeforeCommit
            || fault == .unknownAfterSave || fault == .failAfterFirstMutation || fault == .failAfterOutboxWrite {
            armedFault = .none
        }
        if fault == .diskFullBeforeSave {
            throw PrivateStoreFailure.make(
                .persistenceFailure,
                operation: OperationIdentity(operationID: replay.operationID, attemptID: resynchronizedSnapshot.attemptID),
                scope: replay.scope
            )
        }

        let installationID = self.installationID
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<CommittedEventConsumerAcknowledgementResult, Failure> in
            do {
                context.refreshAllObjects()
                let operationKey = JournalStorageCodec.operationKey(installationID, replay.operationID)
                guard let operation = try Self.fetchJournalRecord(
                    key: operationKey,
                    kind: .operation,
                    as: JournalStoredOperation.self,
                    context: context
                ) else {
                    throw PrivateStoreFailure.make(.invalidInput, scope: replay.scope)
                }
                guard operation.owner == replay.owner.rawValue else {
                    throw PrivateStoreFailure.make(.userRejected, scope: replay.scope)
                }
                guard operation.scope == replay.scope,
                      operation.generations == replay.generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: replay.scope)
                }
                let snapshot = try JournalStorageCodec.snapshot(from: operation.snapshot)
                try Self.validateStoredOperation(
                    operation,
                    snapshot: snapshot,
                    owner: replay.owner,
                    scope: replay.scope,
                    generations: replay.generations
                )
                guard snapshot == resynchronizedSnapshot,
                      resynchronizedSnapshot.scope == replay.scope,
                      resynchronizedSnapshot.generations == replay.generations else {
                    throw PrivateStoreFailure.make(.staleGeneration, scope: replay.scope)
                }

                let acknowledgementKey = try JournalStorageCodec.consumerAcknowledgementKey(
                    installationID: installationID,
                    consumer: consumer,
                    owner: replay.owner,
                    operationID: replay.operationID,
                    scope: replay.scope,
                    generations: replay.generations
                )
                let prior = try Self.fetchJournalRecord(
                    key: acknowledgementKey,
                    kind: .consumerAcknowledgement,
                    as: JournalStoredConsumerAcknowledgement.self,
                    context: context
                )
                if let prior {
                    try Self.validateAcknowledgement(
                        prior,
                        consumer: consumer,
                        operationID: replay.operationID,
                        owner: replay.owner,
                        scope: replay.scope,
                        generations: replay.generations,
                        snapshot: snapshot,
                        snapshotArchive: operation.snapshot,
                        installationID: installationID,
                        context: context
                    )
                    if prior.cursor == snapshot.revision,
                       prior.resynchronizedSnapshotDigest == Data(SHA256.hash(data: operation.snapshot)) {
                        return .success(.acknowledged(prior.cursor))
                    }
                    guard prior.cursor.rawValue < snapshot.revision.rawValue,
                          replay.after == prior.cursor else {
                        throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: replay.operationID, attemptID: snapshot.attemptID), scope: replay.scope)
                    }
                } else if replay.after.rawValue != 0 {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: replay.operationID, attemptID: snapshot.attemptID), scope: replay.scope)
                }

                let scopeKey = try PrivatePersistenceKey.scope(replay.scope, generations: replay.generations)
                let scopeBytes = try PrivatePersistenceKey.encode(replay.scope)
                let generationsBytes = try PrivatePersistenceKey.encode(replay.generations)
                let currentScopeRevision = try Self.currentRevision(
                    for: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                let nextScopeRevision = try Self.incremented(currentScopeRevision, scope: replay.scope)
                let storeRevision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                _ = try Self.incremented(storeRevision, scope: replay.scope)
                let storedAcknowledgement = JournalStoredConsumerAcknowledgement(
                    consumer: consumer,
                    operationID: replay.operationID,
                    owner: replay.owner.rawValue,
                    scope: replay.scope,
                    generations: replay.generations,
                    cursor: snapshot.revision,
                    attemptID: snapshot.attemptID,
                    acknowledgedEventDigest: nil,
                    resynchronizedSnapshotDigest: Data(SHA256.hash(data: operation.snapshot))
                )
                try Self.writeJournalRecord(
                    storedAcknowledgement,
                    key: acknowledgementKey,
                    kind: .consumerAcknowledgement,
                    scope: replay.scope,
                    generations: replay.generations,
                    operation: OperationIdentity(operationID: replay.operationID, attemptID: snapshot.attemptID),
                    revision: nextScopeRevision,
                    context: context
                )
                if fault == .failAfterFirstMutation || fault == .failAfterOutboxWrite {
                    context.rollback()
                    context.refreshAllObjects()
                    throw PrivateStoreFailure.make(.persistenceFailure, scope: replay.scope)
                }
                try Self.writeRevision(
                    try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: replay.scope, generations: replay.generations, value: nextScopeRevision),
                    key: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    in: context
                )
                try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                if Task.isCancelled {
                    context.rollback()
                    throw PrivateStoreFailure.make(.cancelled, scope: replay.scope, certainty: .cancelled)
                }
                if fault == .saveFailedBeforeCommit {
                    context.rollback()
                    context.refreshAllObjects()
                    throw PrivateStoreFailure.make(.persistenceFailure, scope: replay.scope, certainty: .unavailable)
                }
                if fault == .unknownBeforeSave {
                    context.rollback()
                    context.refreshAllObjects()
                    return .success(.unknown)
                }
                do {
                    try context.save()
                } catch {
                    context.rollback()
                    context.refreshAllObjects()
                    let durable = try Self.fetchJournalRecord(
                        key: acknowledgementKey,
                        kind: .consumerAcknowledgement,
                        as: JournalStoredConsumerAcknowledgement.self,
                        context: context
                    )
                    if durable?.cursor == snapshot.revision,
                       durable?.resynchronizedSnapshotDigest == Data(SHA256.hash(data: operation.snapshot)) {
                        return .success(.acknowledged(snapshot.revision))
                    }
                    throw PrivateStoreFailure.make(.persistenceFailure, scope: replay.scope, certainty: .unavailable)
                }
                return .success(fault == .unknownAfterSave ? .unknown : .acknowledged(snapshot.revision))
            } catch let failure as Failure {
                context.rollback()
                context.refreshAllObjects()
                return .failure(failure)
            } catch {
                context.rollback()
                context.refreshAllObjects()
                return .failure(PrivateStoreFailure.make(.persistenceFailure, scope: replay.scope))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        return try result.get()
    }

    private static func validateAcknowledgement(
        _ acknowledgement: JournalStoredConsumerAcknowledgement,
        consumer: CommittedEventConsumerID,
        operationID: OperationID,
        owner: OperationOwner,
        scope: Scope,
        generations: ContextGenerations,
        snapshot: OperationSnapshot,
        snapshotArchive: Data,
        installationID: InstallationID,
        context: NSManagedObjectContext
    ) throws {
        guard acknowledgement.consumer == consumer,
              acknowledgement.operationID == operationID,
              acknowledgement.owner == owner.rawValue,
              acknowledgement.scope == scope,
              acknowledgement.generations == generations,
              acknowledgement.cursor.rawValue <= snapshot.revision.rawValue else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: operationID, attemptID: acknowledgement.attemptID), scope: scope)
        }
        if let digest = acknowledgement.acknowledgedEventDigest {
            guard digest.count == 32 else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
        }
        if let digest = acknowledgement.resynchronizedSnapshotDigest {
            guard digest.count == 32 else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
            if acknowledgement.cursor == snapshot.revision,
               digest != Data(SHA256.hash(data: snapshotArchive)) {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
        }
        if acknowledgement.acknowledgedEventDigest != nil,
           acknowledgement.resynchronizedSnapshotDigest != nil {
            throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
        }
        if acknowledgement.cursor.rawValue > 0 {
            if let event = try fetchJournalRecord(
                key: JournalStorageCodec.eventKey(operationID, acknowledgement.cursor),
                kind: .committedEvent,
                as: JournalStoredCommittedEvent.self,
                context: context
            ) {
                let committedEvent = try JournalStorageCodec.committedEvent(from: event.archive)
                let archiveDigest = Data(SHA256.hash(data: event.archive))
                let identityDigest = try JournalStorageCodec.committedEventDigest(committedEvent)
                let eventDigestMatches: Bool
                if let digest = acknowledgement.acknowledgedEventDigest {
                    eventDigestMatches = digest == archiveDigest || digest == identityDigest
                } else {
                    eventDigestMatches = acknowledgement.resynchronizedSnapshotDigest != nil
                }
                guard event.owner == owner.rawValue,
                      event.scope == scope,
                      event.generations == generations,
                      committedEvent.attemptID == acknowledgement.attemptID,
                      eventDigestMatches else {
                    throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
                }
            } else if acknowledgement.acknowledgedEventDigest == nil && acknowledgement.resynchronizedSnapshotDigest == nil {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
        }
        _ = installationID
    }

    private static func recoveryDelivery(
        for consumer: CommittedEventConsumerID,
        event: CommittedOperationEvent,
        eventRevision: EventSequence,
        scope: Scope,
        generations: ContextGenerations,
        operationSnapshot: OperationSnapshot,
        operationArchive: Data,
        installationID: InstallationID,
        context: NSManagedObjectContext
    ) throws -> RecoveryOutboxHold.Delivery {
        let key = try JournalStorageCodec.consumerAcknowledgementKey(
            installationID: installationID,
            consumer: consumer,
            owner: event.owner,
            operationID: event.operationID,
            scope: scope,
            generations: generations
        )
        guard let acknowledgement = try fetchJournalRecord(
            key: key,
            kind: .consumerAcknowledgement,
            as: JournalStoredConsumerAcknowledgement.self,
            context: context
        ) else { return .awaitingAcknowledgement }
        try validateAcknowledgement(
            acknowledgement,
            consumer: consumer,
            operationID: event.operationID,
            owner: event.owner,
            scope: scope,
            generations: generations,
            snapshot: operationSnapshot,
            snapshotArchive: operationArchive,
            installationID: installationID,
            context: context
        )
        guard acknowledgement.cursor.rawValue >= eventRevision.rawValue else {
            return .awaitingAcknowledgement
        }
        if consumer.recoveryMode == .snapshotReplaceable,
           acknowledgement.resynchronizedSnapshotDigest != nil {
            return .snapshotAcknowledged(through: acknowledgement.cursor)
        }
        return .eventAcknowledged
    }

#if DEBUG
    func armFaultForTesting(_ fault: PrivateStoreFault) {
        armedFault = fault
    }

#if DEBUG
    func armAccountSelectionPublicationFaultForTesting(_ fault: PrivateStoreFault) {
        accountSelectionPublicationFault = fault
    }

    func afterAccountSelectionSaveForTesting(_ action: @escaping @Sendable () -> Void) {
        accountSelectionAfterSave = action
    }

    func armAccountImportPublicationFaultForTesting(_ fault: PrivateStoreFault) {
        accountImportPublicationFault = fault
    }
#endif

    /// Simulates a separately authorized retention pruner in integration tests only.
    func removeCommittedEventForTesting(operationID: OperationID, revision: EventSequence) async throws {
        guard case .ready = readiness, let context = writerContext else {
            throw PrivateStoreFailure.make(.unavailable, scope: nil)
        }
        await PrivateStoreProcessGate.shared.acquire()
        let result = await context.perform { () -> Result<Void, Failure> in
            do {
                context.refreshAllObjects()
                try Self.deleteJournalRecord(
                    key: JournalStorageCodec.eventKey(operationID, revision),
                    kind: .committedEvent,
                    context: context
                )
                try Self.deleteJournalRecord(
                    key: JournalStorageCodec.outboxKey(operationID, revision),
                    kind: .outbox,
                    context: context
                )
                try context.save()
                return .success(())
            } catch let failure as Failure {
                context.rollback()
                context.refreshAllObjects()
                return .failure(failure)
            } catch {
                context.rollback()
                context.refreshAllObjects()
                return .failure(PrivateStoreFailure.make(.persistenceFailure))
            }
        }
        await PrivateStoreProcessGate.shared.release()
        try result.get()
    }
#endif

    private static func applyJournalCommand(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata?,
        installationID: InstallationID,
        schema: StoreSchema,
        now: MonotonicInstant,
        failAfterFirstMutation: Bool,
        failAfterOutboxWrite: Bool,
        failBeforeSave: Bool,
        unknownAfterSave: Bool,
        processIncarnation: UUID,
        context: NSManagedObjectContext
    ) throws -> PrivateJournalSaveDisposition {
        let operationRecord = try fetchJournalRecord(
            key: JournalStorageCodec.operationKey(installationID, command.operationID),
            kind: .operation,
            as: JournalStoredOperation.self,
            context: context
        )
        let persistedSnapshot: OperationSnapshot?
        if case .read(_, let requestedScope, let requestedGenerations, _) = command {
            guard requestedScope.installationID == installationID else {
                throw PrivateStoreFailure.make(.invalidInput)
            }
            guard let operationRecord else {
                throw PrivateStoreFailure.make(.invalidInput)
            }
            guard operationRecord.owner == owner.rawValue else {
                throw PrivateStoreFailure.make(.userRejected)
            }
            guard operationRecord.scope == requestedScope,
                  operationRecord.generations == requestedGenerations else {
                throw PrivateStoreFailure.make(.staleGeneration)
            }
            // Authorize against the stored owner and caller-supplied scope before decoding the
            // snapshot. Unauthorized reads never decode or return private operation metadata.
            persistedSnapshot = try JournalStorageCodec.snapshot(from: operationRecord.snapshot)
        } else {
            persistedSnapshot = try operationRecord.map { try JournalStorageCodec.snapshot(from: $0.snapshot) }
        }

        let scope: Scope
        let generations: ContextGenerations
        switch command {
        case .admit(let plan, _), .admitBackupChild(let plan, _, _): scope = plan.context.scope; generations = plan.context.generations
        case .authorizeBackupChild(_, let childPlan, _): scope = childPlan.context.scope; generations = childPlan.context.generations
        case .transition(let before, _, _): scope = before.scope; generations = before.generations
        case .commitOutcome(let event, _):
            guard let snapshot = event.terminalSnapshot else {
                throw PrivateStoreFailure.make(.invariantViolation, operation: Self.journalIdentity(command))
            }
            scope = snapshot.scope; generations = snapshot.generations
        case .saveRecoveryProposal(let plan): scope = plan.scope; generations = plan.generations
        case .publishOutbox(let event):
            guard let snapshot = event.terminalSnapshot ?? persistedSnapshot else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command))
            }
            scope = snapshot.scope; generations = snapshot.generations
        case .read(_, let requestedScope, let requestedGenerations, _):
            scope = requestedScope; generations = requestedGenerations
        }

        guard scope.installationID == installationID else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
        }
        try command.validate(owner: owner, at: now)
        let scopeKey = try PrivatePersistenceKey.scope(scope, generations: generations)
        let scopeBytes = try PrivatePersistenceKey.encode(scope)
        let generationsBytes = try PrivatePersistenceKey.encode(generations)
        let currentScopeRevision = try currentRevision(
            for: scopeKey,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            schema: schema,
            in: context
        )
        let storeRevision = try storeMetadataRevision(schema: schema, installationID: installationID, in: context)

        if case .read = command {
            if let operationRecord {
                try validateStoredOperation(operationRecord, snapshot: persistedSnapshot!, owner: owner, scope: scope, generations: generations)
            }
            let revision = try StoreRevision(
                schemaID: schema.id,
                schemaVersion: schema.version,
                scope: scope,
                generations: generations,
                value: currentScopeRevision
            )
            guard let persistedSnapshot else { throw PrivateStoreFailure.make(.invalidInput) }
            return .committed(try makeReceipt(command, owner: owner, revision: revision, outcome: .snapshot(persistedSnapshot)))
        }

        let nextScopeRevision = try incremented(currentScopeRevision, scope: scope)
        let nextStoreRevision = try incremented(storeRevision, scope: scope)
        let committedRevision = try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope,
            generations: generations,
            value: nextScopeRevision
        )
        let operationIdentity: OperationIdentity
        switch command {
        case .admit(_, let initial), .admitBackupChild(_, let initial, _): operationIdentity = OperationIdentity(operationID: initial.operationID, attemptID: initial.attemptID)
        case .authorizeBackupChild(let parent, _, _): operationIdentity = parent
        case .transition(let before, _, _): operationIdentity = OperationIdentity(operationID: before.operationID, attemptID: before.attemptID)
        case .commitOutcome(let event, _), .publishOutbox(let event): operationIdentity = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        case .saveRecoveryProposal(let plan): operationIdentity = OperationIdentity(operationID: plan.operationID, attemptID: plan.attemptID)
        case .read: throw PrivateStoreFailure.make(.invariantViolation, operation: Self.journalIdentity(command), scope: scope)
        }

        var mutationCount = 0
        func checkpoint() throws {
            mutationCount += 1
            if failAfterFirstMutation && mutationCount == 1 {
                throw PrivateStoreFailure.make(.persistenceFailure, operation: Self.journalIdentity(command), scope: scope)
            }
        }

        var issuedCapabilityForCommand: ParentLockCapability?
        var output: JournalReceipt.Outcome
        switch command {
        case .authorizeBackupChild(let parentIdentity, let childPlan, let childAttemptID):
            guard let parentRecord = operationRecord,
                  let parentSnapshot = persistedSnapshot,
                  parentRecord.owner == OperationOwner.backups.rawValue,
                  parentSnapshot.plan.kind == .backup,
                  parentSnapshot.operationID == parentIdentity.operationID,
                  parentSnapshot.attemptID == parentIdentity.attemptID,
                  parentSnapshot.plan.parentOperationID == parentIdentity.parentOperationID,
                  parentIdentity.requestID.map({ $0 == parentSnapshot.plan.requestID }) ?? true,
                  parentSnapshot.state == .running,
                  childPlan.parentOperationID == parentIdentity.operationID,
                  OperationOwner.owner(for: childPlan.kind) == .appManagement,
                  childPlan.context.scope == parentSnapshot.scope,
                  childPlan.context.generations == parentSnapshot.generations,
                  let conflictKey = Self.conflictKey(for: childPlan),
                  parentRecord.lockKey == conflictKey,
                  let lock = try fetchJournalRecord(
                    key: JournalStorageCodec.lockKey(conflictKey),
                    kind: .conflictLock,
                    as: JournalStoredConflictLock.self,
                    context: context
                  ),
                  lock.key == conflictKey,
                  lock.rootOperationID == parentIdentity.operationID,
                  lock.rootAttemptID == parentIdentity.attemptID,
                  lock.rootOwner == OperationOwner.backups.rawValue,
                  lock.rootKind == OperationKind.backup.rawValue,
                  lock.rootScope == scope,
                  lock.rootGenerations == generations,
                  lock.rootState == OperationState.running.rawValue,
                  !lock.releaseRequested,
                  !lock.inheritedChildren.contains(where: { $0.operationID == childPlan.operationID }) else {
                throw PrivateStoreFailure.make(.userRejected)
            }
            let expiresAt = min(parentSnapshot.plan.deadline.instant, childPlan.deadline.instant)
            guard now < expiresAt else { throw PrivateStoreFailure.make(.deadlineExceeded) }
            let key = JournalStorageCodec.parentLockCapabilityKey(
                parentIdentity.operationID,
                childPlan.operationID,
                childAttemptID
            )
            if let existing = try fetchJournalRecord(
                key: key,
                kind: .parentLockCapability,
                as: JournalStoredParentLockCapability.self,
                context: context
            ) {
                guard existing.parentOperationID == parentIdentity.operationID,
                      existing.parentAttemptID == parentIdentity.attemptID,
                      try existing.parentPlanVersion.reconstruct() == parentSnapshot.plan.version,
                      existing.childOperationID == childPlan.operationID,
                      existing.childAttemptID == childAttemptID,
                      existing.childRequestID == childPlan.requestID,
                      try existing.childPlanVersion.reconstruct() == childPlan.version,
                      existing.owner == OperationOwner.backups.rawValue,
                      existing.scope == scope,
                      existing.generations == generations,
                      existing.conflictKey == conflictKey,
                      existing.lockID == lock.lockID,
                      existing.expiresAtUptimeNanoseconds == expiresAt.uptimeNanoseconds else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: parentIdentity, scope: scope)
                }
                guard !existing.consumed else {
                    throw PrivateStoreFailure.make(.userRejected, operation: parentIdentity, scope: scope)
                }
                if existing.processIncarnation == processIncarnation {
                    let currentRevision = try StoreRevision(
                        schemaID: schema.id,
                        schemaVersion: schema.version,
                        scope: scope,
                        generations: generations,
                        value: currentScopeRevision
                    )
                    return .committed(try makeReceipt(
                        command,
                        owner: owner,
                        revision: currentRevision,
                        outcome: .backupChildAuthorizationPending
                    ))
                }

                // The old bearer is already invalid in this process incarnation. Remove only
                // that stale digest in the same transaction that installs its replacement.
                try deleteJournalRecord(key: key, kind: .parentLockCapability, context: context)
                try checkpoint()
            }

            // Mint only after the in-transaction pending-binding check. A concurrent repeat
            // observes the first persisted digest and cannot replace a delivered bearer.
            let tokenKey = SymmetricKey(size: .bits256)
            let capability = try ParentLockCapability(proof: tokenKey.withUnsafeBytes { Data($0) })
            issuedCapabilityForCommand = capability
            let digest = Data(SHA256.hash(data: capability.proofBytes))
            let stored = JournalStoredParentLockCapability(
                proofDigest: digest,
                parentOperationID: parentIdentity.operationID,
                parentAttemptID: parentIdentity.attemptID,
                parentPlanVersion: JournalPlanVersionArchive(parentSnapshot.plan.version),
                childOperationID: childPlan.operationID,
                childAttemptID: childAttemptID,
                childRequestID: childPlan.requestID,
                childPlanVersion: JournalPlanVersionArchive(childPlan.version),
                owner: OperationOwner.backups.rawValue,
                scope: scope,
                generations: generations,
                conflictKey: conflictKey,
                lockID: lock.lockID,
                expiresAtUptimeNanoseconds: expiresAt.uptimeNanoseconds,
                processIncarnation: processIncarnation,
                consumed: false
            )
            try writeJournalRecord(
                stored,
                key: key,
                kind: .parentLockCapability,
                scope: scope,
                generations: generations,
                operation: parentIdentity,
                revision: nextScopeRevision,
                context: context
            )
            try checkpoint()
            output = .backupChildCapabilityIssued(capability)

        case .admit(let plan, let initial), .admitBackupChild(let plan, let initial, _):
            let suppliedCapability: ParentLockCapability?
            if case .admitBackupChild(_, _, let capability) = command {
                suppliedCapability = capability
            } else {
                suppliedCapability = nil
            }
            let storedCapability: JournalStoredParentLockCapability?
            if let parentOperationID = plan.parentOperationID,
               let capability = suppliedCapability,
               let conflictKey = Self.conflictKey(for: plan) {
                let capabilityKey = JournalStorageCodec.parentLockCapabilityKey(parentOperationID, plan.operationID, initial.attemptID)
                guard let stored = try fetchJournalRecord(
                    key: capabilityKey,
                    kind: .parentLockCapability,
                    as: JournalStoredParentLockCapability.self,
                    context: context
                ),
                      stored.proofDigest == Data(SHA256.hash(data: capability.proofBytes)),
                      stored.parentOperationID == parentOperationID,
                      stored.childOperationID == plan.operationID,
                      stored.childAttemptID == initial.attemptID,
                      stored.childRequestID == plan.requestID,
                      try stored.childPlanVersion.reconstruct() == plan.version,
                      stored.owner == OperationOwner.backups.rawValue,
                      stored.scope == scope,
                      stored.generations == generations,
                      stored.conflictKey == conflictKey else {
                    throw PrivateStoreFailure.make(.userRejected)
                }
                if stored.consumed {
                    guard operationRecord != nil,
                          persistedSnapshot?.plan == plan,
                          persistedSnapshot?.attemptID == initial.attemptID else {
                        throw PrivateStoreFailure.make(.userRejected)
                    }
                } else {
                    guard stored.processIncarnation == processIncarnation,
                          now.uptimeNanoseconds < stored.expiresAtUptimeNanoseconds,
                          let parent = try loadOperation(parentOperationID, installationID: installationID, context: context),
                          let parentSnapshot = try? JournalStorageCodec.snapshot(from: parent.snapshot),
                          parent.owner == OperationOwner.backups.rawValue,
                          parentSnapshot.attemptID == stored.parentAttemptID,
                          parentSnapshot.state == .running,
                          parentSnapshot.plan.kind == .backup,
                          try stored.parentPlanVersion.reconstruct() == parentSnapshot.plan.version,
                          parent.scope == scope,
                          parent.generations == generations,
                          let lock = try fetchJournalRecord(
                            key: JournalStorageCodec.lockKey(conflictKey),
                            kind: .conflictLock,
                            as: JournalStoredConflictLock.self,
                            context: context
                          ),
                          lock.lockID == stored.lockID,
                          lock.rootOperationID == parentOperationID,
                          lock.rootAttemptID == stored.parentAttemptID,
                          lock.rootState == OperationState.running.rawValue,
                          !lock.releaseRequested else {
                        throw PrivateStoreFailure.make(.userRejected)
                    }
                }
                storedCapability = stored
            } else {
                guard plan.parentOperationID == nil, suppliedCapability == nil else {
                    throw PrivateStoreFailure.make(.userRejected)
                }
                storedCapability = nil
            }
            let requestKey = JournalStorageCodec.requestKey(installationID, plan.requestID)
            if let indexed = try fetchJournalRecord(key: requestKey, kind: .requestIndex, as: JournalStoredRequestIndex.self, context: context) {
                guard let existing = try loadOperation(indexed.operationID, installationID: installationID, context: context),
                      indexed.owner == owner.rawValue,
                      indexed.requestID == plan.requestID,
                      indexed.scope == plan.context.scope,
                      indexed.generations == plan.context.generations,
                      try indexed.planVersion.reconstruct() == plan.version else {
                    throw PrivateStoreFailure.make(.userRejected, operation: Self.journalIdentity(command), scope: scope)
                }
                let existingSnapshot = try JournalStorageCodec.snapshot(from: existing.snapshot)
                guard existingSnapshot.plan == plan else {
                    throw PrivateStoreFailure.make(.userRejected, operation: Self.journalIdentity(command), scope: scope)
                }
                if case .admitBackupChild(_, let requestedInitial, _) = command {
                    guard let storedCapability,
                          storedCapability.consumed,
                          existingSnapshot.attemptID == requestedInitial.attemptID else {
                        throw PrivateStoreFailure.make(.userRejected, operation: Self.journalIdentity(command), scope: scope)
                    }
                }
                try validateDuplicateJournalRecoveryMetadata(
                    recovery, command: command, owner: owner,
                    operation: OperationIdentity(operationID: existingSnapshot.operationID, attemptID: existingSnapshot.attemptID),
                    snapshot: existingSnapshot, context: context
                )
                let duplicateRevision = try StoreRevision(
                    schemaID: schema.id,
                    schemaVersion: schema.version,
                    scope: existing.scope,
                    generations: existing.generations,
                    value: try currentRevision(
                        for: PrivatePersistenceKey.scope(existing.scope, generations: existing.generations),
                        scopeBytes: PrivatePersistenceKey.encode(existing.scope),
                        generationsBytes: PrivatePersistenceKey.encode(existing.generations),
                        schema: schema,
                        in: context
                    )
                )
                return .committed(try makeReceipt(command, owner: owner, revision: duplicateRevision, outcome: .duplicate(existingSnapshot)))
            }
            guard operationRecord == nil, initial.plan == plan else {
                throw PrivateStoreFailure.make(.userRejected, operation: Self.journalIdentity(command), scope: scope)
            }
            let conflictKey = conflictKey(for: plan)
            let lock: JournalStoredConflictLock? = try conflictKey.flatMap { try fetchJournalRecord(key: JournalStorageCodec.lockKey($0), kind: .conflictLock, as: JournalStoredConflictLock.self, context: context) }
            var assignedLockKey: JournalConflictKey?
            if let conflictKey, let lock {
                guard let parentID = plan.parentOperationID,
                      let parent = try loadOperation(parentID, installationID: installationID, context: context),
                      let parentSnapshot = try? JournalStorageCodec.snapshot(from: parent.snapshot),
                      lock.key == conflictKey,
                      parentSnapshot.state == .running,
                      parent.lockKey == conflictKey,
                      parentSnapshot.attemptID == lock.rootAttemptID,
                      parentSnapshot.plan.kind == .backup,
                      parentSnapshot.plan.operationID == lock.rootOperationID,
                      plan.parentOperationID == lock.rootOperationID,
                      lock.rootOwner == OperationOwner.backups.rawValue,
                      lock.rootKind == OperationKind.backup.rawValue,
                      lock.rootScope == scope,
                      lock.rootGenerations == generations,
                      !lock.releaseRequested,
                      let storedCapability,
                      !storedCapability.consumed,
                      storedCapability.lockID == lock.lockID,
                      storedCapability.parentOperationID == parentID,
                      storedCapability.parentAttemptID == parentSnapshot.attemptID else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
                try writeJournalRecord(
                    JournalStoredParentLockCapability(
                        proofDigest: storedCapability.proofDigest,
                        parentOperationID: storedCapability.parentOperationID,
                        parentAttemptID: storedCapability.parentAttemptID,
                        parentPlanVersion: storedCapability.parentPlanVersion,
                        childOperationID: storedCapability.childOperationID,
                        childAttemptID: storedCapability.childAttemptID,
                        childRequestID: storedCapability.childRequestID,
                        childPlanVersion: storedCapability.childPlanVersion,
                        owner: storedCapability.owner,
                        scope: storedCapability.scope,
                        generations: storedCapability.generations,
                        conflictKey: storedCapability.conflictKey,
                        lockID: storedCapability.lockID,
                        expiresAtUptimeNanoseconds: storedCapability.expiresAtUptimeNanoseconds,
                        processIncarnation: storedCapability.processIncarnation,
                        consumed: true
                    ),
                    key: JournalStorageCodec.parentLockCapabilityKey(parentID, plan.operationID, initial.attemptID),
                    kind: .parentLockCapability,
                    scope: scope,
                    generations: generations,
                    operation: operationIdentity,
                    revision: nextScopeRevision,
                    context: context
                )
                try checkpoint()
                assignedLockKey = conflictKey
                let child = JournalLockChild(
                    operationID: plan.operationID,
                    attemptID: initial.attemptID,
                    owner: owner.rawValue,
                    state: initial.state.rawValue
                )
                guard !lock.inheritedChildren.contains(where: { $0.operationID == child.operationID }) else {
                    throw PrivateStoreFailure.make(.invariantViolation, operation: Self.journalIdentity(command), scope: scope)
                }
                let updated = JournalStoredConflictLock(
                    key: lock.key,
                    lockID: lock.lockID,
                    rootOperationID: lock.rootOperationID,
                    rootAttemptID: lock.rootAttemptID,
                    rootOwner: lock.rootOwner,
                    rootKind: lock.rootKind,
                    rootScope: lock.rootScope,
                    rootGenerations: lock.rootGenerations,
                    rootState: lock.rootState,
                    inheritedChildren: lock.inheritedChildren + [child],
                    releaseRequested: lock.releaseRequested
                )
                try writeJournalRecord(updated, key: JournalStorageCodec.lockKey(conflictKey), kind: .conflictLock, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
                try checkpoint()
            } else if let conflictKey, plan.parentOperationID == nil {
                assignedLockKey = conflictKey
                let newLock = JournalStoredConflictLock(
                    key: conflictKey,
                    lockID: UUID(),
                    rootOperationID: plan.operationID,
                    rootAttemptID: initial.attemptID,
                    rootOwner: owner.rawValue,
                    rootKind: plan.kind.rawValue,
                    rootScope: scope,
                    rootGenerations: generations,
                    rootState: initial.state.rawValue,
                    inheritedChildren: [],
                    releaseRequested: false
                )
                try writeJournalRecord(newLock, key: JournalStorageCodec.lockKey(conflictKey), kind: .conflictLock, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
                try checkpoint()
            } else if plan.parentOperationID != nil {
                // A parent operation without a common installed-app key cannot authorize inheritance.
                throw PrivateStoreFailure.make(.userRejected, operation: Self.journalIdentity(command), scope: scope)
            }
            let stored = JournalStoredOperation(
                operationID: plan.operationID,
                requestID: plan.requestID,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                snapshot: try JournalStorageCodec.snapshot(initial),
                lockKey: assignedLockKey,
                installedState: nil,
                lastTransactionID: UUID().uuidString
            )
            try writeJournalRecord(stored, key: JournalStorageCodec.operationKey(installationID, plan.operationID), kind: .operation, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
            try checkpoint()
            let index = JournalStoredRequestIndex(
                requestID: plan.requestID,
                operationID: plan.operationID,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                planVersion: JournalPlanVersionArchive(plan.version)
            )
            try writeJournalRecord(index, key: requestKey, kind: .requestIndex, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
            try checkpoint()
            output = .admitted(initial)

        case .transition(let before, let event, let committedSnapshot):
            guard let current = persistedSnapshot, let operationRecord else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            try validateStoredOperation(operationRecord, snapshot: current, owner: owner, scope: scope, generations: generations)
            let archive = try JournalStorageCodec.committedEvent(before: before, event: event, committedSnapshot: committedSnapshot)
            let eventKey = JournalStorageCodec.eventKey(command.operationID, committedSnapshot.revision)
            let outboxKey = JournalStorageCodec.outboxKey(command.operationID, committedSnapshot.revision)
            if let prior = try fetchJournalRecord(key: eventKey, kind: .committedEvent, as: JournalStoredCommittedEvent.self, context: context) {
                let outbox = try fetchJournalRecord(key: outboxKey, kind: .outbox, as: JournalStoredOutbox.self, context: context)
                guard prior.operationID == command.operationID,
                      prior.revision == committedSnapshot.revision,
                      prior.owner == owner.rawValue,
                      prior.scope == scope,
                      prior.generations == generations,
                      prior.archive == archive,
                      current == committedSnapshot,
                      outbox?.operationID == command.operationID,
                      outbox?.revision == committedSnapshot.revision,
                      outbox?.committedEvent == archive,
                      outbox?.owner == owner.rawValue,
                      outbox?.scope == scope,
                      outbox?.generations == generations,
                      outbox?.installedState == nil else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
                try validateDuplicateJournalRecoveryMetadata(
                    recovery, command: command, owner: owner,
                    operation: OperationIdentity(operationID: committedSnapshot.operationID, attemptID: committedSnapshot.attemptID),
                    snapshot: committedSnapshot, context: context
                )
                let duplicateRevision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: currentScopeRevision)
                let envelope = try JournalStorageCodec.committedEvent(from: prior.archive)
                return try .committed(makeReceipt(command, owner: owner, revision: duplicateRevision, outcome: .transitioned(envelope)))
            }
            guard current == before, committedSnapshot.state != .succeeded,
                  committedSnapshot.state != .failed, committedSnapshot.state != .cancelled else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            try writeJournalRecord(
                JournalStoredCommittedEvent(operationID: command.operationID, revision: committedSnapshot.revision, owner: owner.rawValue, scope: scope, generations: generations, archive: archive),
                key: eventKey,
                kind: .committedEvent,
                scope: scope,
                generations: generations,
                operation: OperationIdentity(operationID: command.operationID, attemptID: committedSnapshot.attemptID),
                revision: nextScopeRevision,
                context: context
            )
            try checkpoint()
            let updated = JournalStoredOperation(
                operationID: command.operationID,
                requestID: current.plan.requestID,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                snapshot: try JournalStorageCodec.snapshot(committedSnapshot),
                lockKey: operationRecord.lockKey,
                installedState: operationRecord.installedState,
                lastTransactionID: UUID().uuidString
            )
            try writeJournalRecord(updated, key: JournalStorageCodec.operationKey(installationID, command.operationID), kind: .operation, scope: scope, generations: generations, operation: OperationIdentity(operationID: command.operationID, attemptID: committedSnapshot.attemptID), revision: nextScopeRevision, context: context)
            try checkpoint()
            let outbox = JournalStoredOutbox(
                operationID: command.operationID,
                revision: committedSnapshot.revision,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                committedEvent: archive,
                installedState: nil
            )
            try writeJournalRecord(
                outbox,
                key: outboxKey,
                kind: .outbox,
                scope: scope,
                generations: generations,
                operation: OperationIdentity(operationID: command.operationID, attemptID: committedSnapshot.attemptID),
                revision: nextScopeRevision,
                context: context
            )
            try checkpoint()
            if failAfterOutboxWrite {
                throw PrivateStoreFailure.make(.persistenceFailure, operation: Self.journalIdentity(command), scope: scope)
            }
            try updateLock(for: updated, snapshot: committedSnapshot, releasing: false, revision: nextScopeRevision, context: context)
            output = .transitioned(try CommittedOperationEvent(before: before, event: event, committedSnapshot: committedSnapshot))

        case .commitOutcome(let event, let installedState):
            guard let terminal = event.terminalSnapshot,
                  let stored = try loadOperation(command.operationID, installationID: installationID, context: context) else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            let current = try JournalStorageCodec.snapshot(from: stored.snapshot)
            guard stored.owner == owner.rawValue,
                  stored.scope == scope,
                  stored.generations == generations else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            let eventKey = JournalStorageCodec.eventKey(command.operationID, event.committedRevision)
            let outboxKey = JournalStorageCodec.outboxKey(command.operationID, event.committedRevision)
            if let existing = try fetchJournalRecord(key: outboxKey, kind: .outbox, as: JournalStoredOutbox.self, context: context) {
                let archivedEvent = try JournalStorageCodec.committedEvent(from: existing.committedEvent)
                guard archivedEvent == event,
                      existing.operationID == command.operationID,
                      existing.revision == event.committedRevision,
                      existing.owner == owner.rawValue,
                      existing.scope == scope,
                      existing.generations == generations,
                      current == terminal,
                      existing.installedState == (try installedState.map(JournalStorageCodec.installedState)) else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
                try validateDuplicateJournalRecoveryMetadata(
                    recovery, command: command, owner: owner,
                    operation: OperationIdentity(operationID: terminal.operationID, attemptID: terminal.attemptID),
                    snapshot: terminal, context: context
                )
                let duplicateRevision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: currentScopeRevision)
                return .committed(try makeReceipt(command, owner: owner, revision: duplicateRevision, outcome: .outcomeCommitted(event, installedState: installedState)))
            }
            let acceptedEvent = try CommittedOperationEvent(before: current, event: event.event, committedSnapshot: terminal)
            guard acceptedEvent == event else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            let eventArchive = try JournalStorageCodec.committedEvent(before: current, event: event.event, committedSnapshot: terminal)
            if let previousEvent = try fetchJournalRecord(key: eventKey, kind: .committedEvent, as: JournalStoredCommittedEvent.self, context: context) {
                guard previousEvent.operationID == command.operationID,
                      previousEvent.revision == event.committedRevision,
                      previousEvent.owner == owner.rawValue,
                      previousEvent.scope == scope,
                      previousEvent.generations == generations,
                      previousEvent.archive == eventArchive else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
            }
            let eventRecord = JournalStoredCommittedEvent(
                operationID: command.operationID,
                revision: event.committedRevision,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                archive: eventArchive
            )
            try writeJournalRecord(
                eventRecord,
                key: eventKey,
                kind: .committedEvent,
                scope: scope,
                generations: generations,
                operation: operationIdentity,
                revision: nextScopeRevision,
                context: context
            )
            try checkpoint()
            let updated = JournalStoredOperation(
                operationID: command.operationID,
                requestID: stored.requestID,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                snapshot: try JournalStorageCodec.snapshot(terminal),
                lockKey: stored.lockKey,
                installedState: try installedState.map(JournalStorageCodec.installedState),
                lastTransactionID: UUID().uuidString
            )
            try writeJournalRecord(updated, key: JournalStorageCodec.operationKey(installationID, command.operationID), kind: .operation, scope: scope, generations: generations, operation: OperationIdentity(operationID: command.operationID, attemptID: terminal.attemptID), revision: nextScopeRevision, context: context)
            try checkpoint()
            let outbox = JournalStoredOutbox(
                operationID: command.operationID,
                revision: event.committedRevision,
                owner: owner.rawValue,
                scope: scope,
                generations: generations,
                committedEvent: eventArchive,
                installedState: updated.installedState
            )
            try writeJournalRecord(outbox, key: outboxKey, kind: .outbox, scope: scope, generations: generations, operation: OperationIdentity(operationID: command.operationID, attemptID: terminal.attemptID), revision: nextScopeRevision, context: context)
            try checkpoint()
            try updateLock(for: updated, snapshot: terminal, releasing: terminal.state.isTerminal, revision: nextScopeRevision, context: context)
            output = .outcomeCommitted(event, installedState: installedState)

        case .publishOutbox(let event):
            let archive = try existingEventArchive(event, installationID: installationID, context: context)
            let key = JournalStorageCodec.outboxKey(event.operationID, event.committedRevision)
            if let prior = try fetchJournalRecord(key: key, kind: .outbox, as: JournalStoredOutbox.self, context: context) {
                guard prior.operationID == event.operationID,
                      prior.revision == event.committedRevision,
                      prior.owner == owner.rawValue,
                      prior.scope == scope,
                      prior.generations == generations,
                      prior.committedEvent == archive else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
                try validateDuplicateJournalRecoveryMetadata(
                    recovery, command: command, owner: owner,
                    operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID),
                    snapshot: persistedSnapshot, context: context
                )
                let duplicateRevision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: currentScopeRevision)
                return try .committed(makeReceipt(command, owner: owner, revision: duplicateRevision, outcome: .outboxPublished(event)))
            }
            let outbox = JournalStoredOutbox(operationID: event.operationID, revision: event.committedRevision, owner: owner.rawValue, scope: scope, generations: generations, committedEvent: archive, installedState: nil)
            try writeJournalRecord(outbox, key: key, kind: .outbox, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
            try checkpoint()
            output = .outboxPublished(event)

        case .saveRecoveryProposal(let plan):
            guard let stored = try loadOperation(plan.operationID, installationID: installationID, context: context),
                  stored.owner == owner.rawValue,
                  stored.scope == plan.scope,
                  stored.generations == plan.generations,
                  try JournalStorageCodec.snapshot(from: stored.snapshot).attemptID == plan.attemptID,
                  try JournalStorageCodec.snapshot(from: stored.snapshot).revision == plan.committedRevision else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
            }
            let proposal = JournalRecoveryPlanArchive(plan)
            let payload = try proposal.encode()
            let key = JournalStorageCodec.recoveryKey(plan.operationID, plan.id)
            if let prior = try fetchJournalRecord(key: key, kind: .recoveryProposal, as: JournalStoredRecoveryProposal.self, context: context) {
                guard prior.operationID == plan.operationID,
                      prior.owner == owner.rawValue,
                      prior.planID == plan.id,
                      prior.scope == scope,
                      prior.generations == generations,
                      prior.plan == payload else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: Self.journalIdentity(command), scope: scope)
                }
                try validateDuplicateJournalRecoveryMetadata(
                    recovery, command: command, owner: owner, operation: operationIdentity,
                    snapshot: try JournalStorageCodec.snapshot(from: stored.snapshot), context: context
                )
                let duplicateRevision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: currentScopeRevision)
                return try .committed(makeReceipt(command, owner: owner, revision: duplicateRevision, outcome: .recoveryStored(plan)))
            }
            let storedProposal = JournalStoredRecoveryProposal(operationID: plan.operationID, owner: owner.rawValue, planID: plan.id, scope: scope, generations: generations, plan: payload)
            try writeJournalRecord(storedProposal, key: key, kind: .recoveryProposal, scope: scope, generations: generations, operation: operationIdentity, revision: nextScopeRevision, context: context)
            try checkpoint()
            output = .recoveryStored(plan)

        case .read:
            throw PrivateStoreFailure.make(.invariantViolation, operation: Self.journalIdentity(command), scope: scope)
        }

        if let recovery {
            let currentSnapshot = try Self.recoverySnapshot(for: command, fallback: persistedSnapshot)
            try persistJournalRecoveryMetadata(
                recovery,
                command: command,
                owner: owner,
                operation: OperationIdentity(operationID: currentSnapshot.operationID, attemptID: currentSnapshot.attemptID),
                scope: currentSnapshot.scope,
                generations: currentSnapshot.generations,
                operationRevision: currentSnapshot.revision.rawValue,
                operationState: currentSnapshot.state,
                recordRevision: nextScopeRevision,
                appliedStoreRevision: nextStoreRevision,
                context: context
            )
            try checkpoint()
        }

        try writeRevision(
            try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: nextScopeRevision),
            key: scopeKey,
            scopeBytes: scopeBytes,
            generationsBytes: generationsBytes,
            in: context
        )
        try incrementStoreRevision(schema: schema, installationID: installationID, in: context)
        if Task.isCancelled {
            context.rollback()
            throw PrivateStoreFailure.make(.cancelled, operation: Self.journalIdentity(command), scope: scope)
        }
        if failBeforeSave {
            context.rollback()
            context.refreshAllObjects()
            throw PrivateStoreFailure.make(.persistenceFailure, operation: operationIdentity, scope: scope, certainty: .unavailable)
        }
        let committedReceipt = try makeReceipt(command, owner: owner, revision: committedRevision, outcome: output)
        var unknownAfterSaveReceipt: JournalReceipt?
        if unknownAfterSave {
            let failure = JournalInfrastructureFailure.make(.unknownOutcome, operationID: command.operationID, attemptID: operationIdentity.attemptID, scope: scope, certainty: .unknown)
            unknownAfterSaveReceipt = try makeReceipt(command, owner: owner, revision: committedRevision, outcome: .unknown(failure))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
            context.refreshAllObjects()
            let observedRevision: UInt64
            let exactCommittedState: Bool
            do {
                observedRevision = try currentRevision(
                    for: scopeKey,
                    scopeBytes: scopeBytes,
                    generationsBytes: generationsBytes,
                    schema: schema,
                    in: context
                )
                exactCommittedState = try Self.journalCommandMatchesCommittedState(
                    command,
                    owner: owner,
                    recovery: recovery,
                    installationID: installationID,
                    issuedCapability: issuedCapabilityForCommand,
                    context: context
                )
            } catch {
                return .unknown(try makeReceipt(
                    command,
                    owner: owner,
                    revision: committedRevision,
                    outcome: .unknown(JournalInfrastructureFailure.make(
                        .unknownOutcome,
                        operationID: command.operationID,
                        attemptID: operationIdentity.attemptID,
                        scope: scope,
                        certainty: .unknown
                    ))
                ))
            }
            if observedRevision == currentScopeRevision {
                throw PrivateStoreFailure.make(
                    .persistenceFailure,
                    operation: operationIdentity,
                    scope: scope,
                    certainty: .unavailable,
                    phase: .committing
                )
            }
            if observedRevision == nextScopeRevision, exactCommittedState {
                return .committed(committedReceipt)
            }
            let failure = JournalInfrastructureFailure.make(
                .unknownOutcome,
                operationID: command.operationID,
                attemptID: operationIdentity.attemptID,
                scope: scope,
                certainty: .unknown
            )
            return .unknown(try makeReceipt(command, owner: owner, revision: committedRevision, outcome: .unknown(failure)))
        }
        if let unknownAfterSaveReceipt { return .unknown(unknownAfterSaveReceipt) }
        return .committed(committedReceipt)
    }

    private static func journalCommandMatchesCommittedState(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata?,
        installationID: InstallationID,
        issuedCapability: ParentLockCapability?,
        context: NSManagedObjectContext
    ) throws -> Bool {
        switch command {
        case .admit(let plan, let initial), .admitBackupChild(let plan, let initial, _):
            guard let stored = try fetchJournalRecord(
                key: JournalStorageCodec.operationKey(installationID, plan.operationID),
                kind: .operation,
                as: JournalStoredOperation.self,
                context: context
            ),
                  stored.owner == owner.rawValue,
                  stored.scope == plan.context.scope,
                  stored.generations == plan.context.generations,
                  stored.snapshot == (try JournalStorageCodec.snapshot(initial)),
                  let index = try fetchJournalRecord(
                    key: JournalStorageCodec.requestKey(installationID, plan.requestID),
                    kind: .requestIndex,
                    as: JournalStoredRequestIndex.self,
                    context: context
                  ),
                  index.operationID == plan.operationID,
                  index.owner == owner.rawValue,
                  index.scope == plan.context.scope,
                  index.generations == plan.context.generations,
                  try index.planVersion.reconstruct() == plan.version else { return false }
            if let parentOperationID = plan.parentOperationID {
                guard case .admitBackupChild(_, _, let capability) = command,
                      let conflictKey = conflictKey(for: plan),
                      let storedCapability = try fetchJournalRecord(
                        key: JournalStorageCodec.parentLockCapabilityKey(parentOperationID, plan.operationID, initial.attemptID),
                        kind: .parentLockCapability,
                        as: JournalStoredParentLockCapability.self,
                        context: context
                      ),
                      storedCapability.consumed,
                      storedCapability.proofDigest == Data(SHA256.hash(data: capability.proofBytes)),
                      let lock = try fetchJournalRecord(
                        key: JournalStorageCodec.lockKey(conflictKey),
                        kind: .conflictLock,
                        as: JournalStoredConflictLock.self,
                        context: context
                      ),
                      lock.rootOperationID == parentOperationID,
                      lock.inheritedChildren.contains(where: {
                        $0.operationID == plan.operationID && $0.attemptID == initial.attemptID && $0.owner == owner.rawValue
                      }) else { return false }
            }
            try validateDuplicateJournalRecoveryMetadata(
                recovery, command: command, owner: owner,
                operation: OperationIdentity(operationID: initial.operationID, attemptID: initial.attemptID),
                snapshot: initial, context: context
            )
            return true

        case .authorizeBackupChild(let parent, let childPlan, let childAttemptID):
            guard let issuedCapability,
                  let conflictKey = conflictKey(for: childPlan),
                  let stored = try fetchJournalRecord(
                    key: JournalStorageCodec.parentLockCapabilityKey(parent.operationID, childPlan.operationID, childAttemptID),
                    kind: .parentLockCapability,
                    as: JournalStoredParentLockCapability.self,
                    context: context
                  ) else { return false }
            let storedChildVersion = try stored.childPlanVersion.reconstruct()
            return stored.proofDigest == Data(SHA256.hash(data: issuedCapability.proofBytes))
                && stored.parentOperationID == parent.operationID
                && stored.parentAttemptID == parent.attemptID
                && stored.childOperationID == childPlan.operationID
                && stored.childAttemptID == childAttemptID
                && stored.childRequestID == childPlan.requestID
                && storedChildVersion == childPlan.version
                && stored.owner == OperationOwner.backups.rawValue
                && stored.scope == childPlan.context.scope
                && stored.generations == childPlan.context.generations
                && stored.conflictKey == conflictKey
                && !stored.consumed

        case .transition(let before, let event, let committedSnapshot):
            let archive = try JournalStorageCodec.committedEvent(before: before, event: event, committedSnapshot: committedSnapshot)
            guard let operation = try fetchJournalRecord(
                key: JournalStorageCodec.operationKey(installationID, command.operationID),
                kind: .operation,
                as: JournalStoredOperation.self,
                context: context
            ),
                  operation.owner == owner.rawValue,
                  operation.snapshot == (try JournalStorageCodec.snapshot(committedSnapshot)),
                  let committed = try fetchJournalRecord(
                    key: JournalStorageCodec.eventKey(command.operationID, committedSnapshot.revision),
                    kind: .committedEvent,
                    as: JournalStoredCommittedEvent.self,
                    context: context
                  ),
                  committed.archive == archive,
                  let outbox = try fetchJournalRecord(
                    key: JournalStorageCodec.outboxKey(command.operationID, committedSnapshot.revision),
                    kind: .outbox,
                    as: JournalStoredOutbox.self,
                    context: context
                  ) else { return false }
            guard outbox.committedEvent == archive, outbox.owner == owner.rawValue,
                  outbox.scope == committedSnapshot.scope, outbox.generations == committedSnapshot.generations else {
                return false
            }
            try validateDuplicateJournalRecoveryMetadata(
                recovery, command: command, owner: owner,
                operation: OperationIdentity(operationID: committedSnapshot.operationID, attemptID: committedSnapshot.attemptID),
                snapshot: committedSnapshot, context: context
            )
            return true

        case .commitOutcome(let event, let installedState):
            guard let terminal = event.terminalSnapshot,
                  let operation = try fetchJournalRecord(
                    key: JournalStorageCodec.operationKey(installationID, command.operationID),
                    kind: .operation,
                    as: JournalStoredOperation.self,
                    context: context
                  ),
                  operation.owner == owner.rawValue,
                  operation.snapshot == (try JournalStorageCodec.snapshot(terminal)),
                  let outbox = try fetchJournalRecord(
                    key: JournalStorageCodec.outboxKey(command.operationID, event.committedRevision),
                    kind: .outbox,
                    as: JournalStoredOutbox.self,
                    context: context
                  ),
                  let eventRecord = try fetchJournalRecord(
                    key: JournalStorageCodec.eventKey(command.operationID, event.committedRevision),
                    kind: .committedEvent,
                    as: JournalStoredCommittedEvent.self,
                    context: context
                  ) else { return false }
            let archivedEvent = try JournalStorageCodec.committedEvent(from: eventRecord.archive)
            let expectedInstalledState = try installedState.map(JournalStorageCodec.installedState)
            guard outbox.owner == owner.rawValue,
                  archivedEvent == event,
                  outbox.committedEvent == eventRecord.archive,
                  outbox.installedState == expectedInstalledState else { return false }
            try validateDuplicateJournalRecoveryMetadata(
                recovery, command: command, owner: owner,
                operation: OperationIdentity(operationID: terminal.operationID, attemptID: terminal.attemptID),
                snapshot: terminal, context: context
            )
            return true

        case .saveRecoveryProposal(let plan):
            let key = JournalStorageCodec.recoveryKey(plan.operationID, plan.id)
            guard let stored = try fetchJournalRecord(
                key: key,
                kind: .recoveryProposal,
                as: JournalStoredRecoveryProposal.self,
                context: context
            ) else { return false }
            let expectedPayload = try JournalRecoveryPlanArchive(plan).encode()
            guard stored.owner == owner.rawValue && stored.planID == plan.id
                    && stored.scope == plan.scope && stored.generations == plan.generations
                    && stored.plan == expectedPayload,
                  let operationRow = try fetchJournalRecord(
                    key: JournalStorageCodec.operationKey(installationID, plan.operationID),
                    kind: .operation, as: JournalStoredOperation.self, context: context
                  ) else { return false }
            let snapshot = try JournalStorageCodec.snapshot(from: operationRow.snapshot)
            try validateDuplicateJournalRecoveryMetadata(
                recovery, command: command, owner: owner,
                operation: OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID),
                snapshot: snapshot, context: context
            )
            return true

        case .publishOutbox(let event):
            guard let row = try fetchJournalRecord(
                key: JournalStorageCodec.outboxKey(event.operationID, event.committedRevision),
                kind: .outbox,
                as: JournalStoredOutbox.self,
                context: context
            ) else { return false }
            let archive = try existingEventArchive(event, installationID: installationID, context: context)
            return row.owner == owner.rawValue && row.committedEvent == archive

        case .read:
            return false
        }
    }

    private static func makeReceipt(
        _ command: JournalCommand,
        owner: OperationOwner,
        revision: StoreRevision,
        outcome: JournalReceipt.Outcome
    ) throws -> JournalReceipt {
        try JournalReceipt(command: command, owner: owner, revision: revision, outcome: outcome)
    }

    private static func incremented(_ value: UInt64, scope: Scope) throws -> UInt64 {
        let (next, overflow) = value.addingReportingOverflow(1)
        guard !overflow else { throw PrivateStoreFailure.make(.invariantViolation, scope: scope) }
        return next
    }

    private static func conflictKey(for plan: OperationPlan) -> JournalConflictKey? {
        guard [.install, .reinstall, .update, .selfUpdate, .profileRefresh, .fullResign, .remove, .backup, .activate, .deactivate, .restore].contains(plan.kind),
              case .installed(let appKey) = plan.context.scope.appID else { return nil }
        return JournalConflictKey(installationID: plan.context.scope.installationID, deviceID: appKey.deviceID, effectiveBundleID: appKey.effectiveBundleID)
    }

    private static func journalIdentity(_ command: JournalCommand) -> OperationIdentity? {
        switch command {
        case .admit(_, let initial): OperationIdentity(operationID: initial.operationID, attemptID: initial.attemptID)
        case .authorizeBackupChild(let parent, _, _): parent
        case .admitBackupChild(_, let initial, _): OperationIdentity(operationID: initial.operationID, attemptID: initial.attemptID)
        case .transition(let before, _, _): OperationIdentity(operationID: before.operationID, attemptID: before.attemptID)
        case .commitOutcome(let event, _), .publishOutbox(let event): OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        case .saveRecoveryProposal(let plan): OperationIdentity(operationID: plan.operationID, attemptID: plan.attemptID)
        case .read: nil
        }
    }

    private static func validateStoredOperation(
        _ stored: JournalStoredOperation,
        snapshot: OperationSnapshot,
        owner: OperationOwner,
        scope: Scope,
        generations: ContextGenerations
    ) throws {
        guard stored.operationID == snapshot.operationID,
              stored.requestID == snapshot.plan.requestID,
              stored.owner == owner.rawValue,
              stored.scope == scope,
              stored.generations == generations,
              snapshot.scope == scope,
              snapshot.generations == generations,
              OperationOwner.owner(for: snapshot.plan.kind) == owner else {
            throw PrivateStoreFailure.make(.staleGeneration)
        }
    }

    private static func loadOperation(
        _ id: OperationID,
        installationID: InstallationID,
        context: NSManagedObjectContext
    ) throws -> JournalStoredOperation? {
        guard let stored = try fetchJournalRecord(key: JournalStorageCodec.operationKey(installationID, id), kind: .operation, as: JournalStoredOperation.self, context: context) else { return nil }
        let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
        guard snapshot.operationID == id,
              stored.operationID == id,
              snapshot.scope == stored.scope,
              snapshot.generations == stored.generations,
              snapshot.plan.requestID == stored.requestID,
              stored.lockKey == conflictKey(for: snapshot.plan),
              stored.owner == OperationOwner.owner(for: snapshot.plan.kind).rawValue,
              try JournalStorageCodec.snapshot(snapshot) == stored.snapshot else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: id, attemptID: snapshot.attemptID), scope: stored.scope)
        }
        return stored
    }

    private static func loadEvent(
        _ event: CommittedOperationEvent,
        installationID: InstallationID,
        context: NSManagedObjectContext
    ) throws -> CommittedOperationEvent? {
        let key = JournalStorageCodec.eventKey(event.operationID, event.committedRevision)
        guard let stored = try fetchJournalRecord(key: key, kind: .committedEvent, as: JournalStoredCommittedEvent.self, context: context) else { return nil }
        guard stored.operationID == event.operationID,
              stored.revision == event.committedRevision,
              stored.owner == event.owner.rawValue else { throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: stored.scope) }
        let decoded = try JournalStorageCodec.committedEvent(from: stored.archive)
        guard decoded == event else { return nil }
        _ = installationID
        return decoded
    }

    private static func existingEventArchive(
        _ event: CommittedOperationEvent,
        installationID: InstallationID,
        context: NSManagedObjectContext
    ) throws -> Data {
        guard let record = try fetchJournalRecord(
            key: JournalStorageCodec.eventKey(event.operationID, event.committedRevision),
            kind: .committedEvent,
            as: JournalStoredCommittedEvent.self,
            context: context
        ) else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: event.terminalSnapshot?.scope)
        }
        let decoded = try JournalStorageCodec.committedEvent(from: record.archive)
        guard decoded == event,
              record.owner == event.owner.rawValue,
              record.scope.installationID == installationID else {
            throw PrivateStoreFailure.make(.staleGeneration, operation: OperationIdentity(operationID: event.operationID, attemptID: event.attemptID), scope: event.terminalSnapshot?.scope)
        }
        return record.archive
    }

    private static func updateLock(
        for stored: JournalStoredOperation,
        snapshot: OperationSnapshot,
        releasing: Bool,
        revision: UInt64,
        context: NSManagedObjectContext
    ) throws {
        guard let conflictKey = stored.lockKey else { return }
        let key = try JournalStorageCodec.lockKey(conflictKey)
        guard let lock = try fetchJournalRecord(key: key, kind: .conflictLock, as: JournalStoredConflictLock.self, context: context) else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: OperationIdentity(operationID: stored.operationID, attemptID: snapshot.attemptID), scope: stored.scope)
        }
        if lock.rootOperationID == stored.operationID, snapshot.state != .running {
            try revokeUnconsumedParentLockCapabilities(parentOperationID: stored.operationID, context: context)
        }
        let updated: JournalStoredConflictLock
        if lock.rootOperationID == stored.operationID {
            let releaseRequested = releasing
            if releaseRequested && lock.inheritedChildren.isEmpty {
                try deleteJournalRecord(key: key, context: context)
                return
            }
            updated = JournalStoredConflictLock(
                key: lock.key, lockID: lock.lockID, rootOperationID: lock.rootOperationID,
                rootAttemptID: lock.rootAttemptID, rootOwner: lock.rootOwner, rootKind: lock.rootKind,
                rootScope: lock.rootScope, rootGenerations: lock.rootGenerations,
                rootState: snapshot.state.rawValue, inheritedChildren: lock.inheritedChildren,
                releaseRequested: releaseRequested
            )
        } else {
            let children = lock.inheritedChildren.filter { $0.operationID != stored.operationID }
            if releasing && lock.releaseRequested && children.isEmpty {
                try deleteJournalRecord(key: key, context: context)
                return
            }
            let child = JournalLockChild(operationID: stored.operationID, attemptID: snapshot.attemptID, owner: stored.owner, state: snapshot.state.rawValue)
            let finalChildren = releasing ? children : (children.filter { $0.operationID != child.operationID } + [child])
            updated = JournalStoredConflictLock(
                key: lock.key, lockID: lock.lockID, rootOperationID: lock.rootOperationID,
                rootAttemptID: lock.rootAttemptID, rootOwner: lock.rootOwner, rootKind: lock.rootKind,
                rootScope: lock.rootScope, rootGenerations: lock.rootGenerations,
                rootState: lock.rootState, inheritedChildren: finalChildren,
                releaseRequested: lock.releaseRequested
            )
        }
        try writeJournalRecord(
            updated, key: key, kind: .conflictLock, scope: stored.scope,
            generations: stored.generations,
            operation: OperationIdentity(operationID: stored.operationID, attemptID: snapshot.attemptID),
            revision: revision, context: context
        )
    }

    private static func fetchJournalRecord<T: Codable & Sendable>(
        key: String,
        kind: JournalRecordKind,
        as type: T.Type,
        context: NSManagedObjectContext
    ) throws -> T? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let row = rows.first else { return nil }
        return try validateJournalStorageRow(row, key: key, kind: kind, as: type)
    }

    private static func validateJournalStorageRow<T: Codable & Sendable>(
        _ row: NSManagedObject, key: String, kind: JournalRecordKind, as type: T.Type
    ) throws -> T {
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == kind.rawValue,
              row.value(forKey: "codecVersion") as? Int64 == JournalStorageEnvelope.currentVersion,
              let revision = PrivateStore.parseRevision(row.value(forKey: "recordRevision")), revision > 0,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        guard try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              let operationData = row.value(forKey: "operationData") as? Data,
              let operation = try? PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData),
              try PrivatePersistenceKey.encode(operation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try decodeJournalPayload(row, kind: kind, as: type)
    }

    private static func decodeJournalPayload<T: Codable & Sendable>(
        _ row: NSManagedObject, kind: JournalRecordKind, as type: T.Type
    ) throws -> T {
        guard let payload = row.value(forKey: "payload") as? Data,
              payload.count <= maximumEncodedRecordBytes else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let envelope = try JournalStorageCodec.decode(JournalStorageEnvelope.self, from: payload)
        try envelope.validate(kind: kind)
        return try JournalStorageCodec.decode(type, from: envelope.payload)
    }

    private static func writeJournalRecord<T: Encodable & Sendable>(
        _ value: T,
        key: String,
        kind: JournalRecordKind,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity,
        revision: UInt64,
        context: NSManagedObjectContext
    ) throws {
        let payload = try JournalStorageCodec.encode(value)
        let envelope = try JournalStorageCodec.encode(JournalStorageEnvelope(kind: kind, payload: payload))
        guard envelope.count <= PrivateStore.maximumEncodedRecordBytes else { throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: scope) }
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope) }
        if let existing = rows.first {
            guard existing.value(forKey: "ownerCode") as? Int16 == Int16.min,
                  existing.value(forKey: "recordTypeCode") as? Int16 == kind.rawValue else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        }
        let row = try rows.first ?? NSManagedObject(entity: entity(named: "OwnerRecord", in: context), insertInto: context)
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(kind.rawValue, forKey: "recordTypeCode")
        row.setValue(try PrivatePersistenceKey.encode(scope), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(generations), forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(operation), forKey: "operationData")
        row.setValue(String(revision), forKey: "recordRevision")
        row.setValue(JournalStorageEnvelope.currentVersion, forKey: "codecVersion")
        row.setValue(envelope, forKey: "payload")
    }

    private static func deleteJournalRecord(key: String, context: NSManagedObjectContext) throws {
        try deleteJournalRecord(key: key, kind: .conflictLock, context: context)
    }

    private static func deleteJournalRecord(key: String, kind: JournalRecordKind, context: NSManagedObjectContext) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
        if let row = rows.first {
            guard row.value(forKey: "ownerCode") as? Int16 == Int16.min,
                  row.value(forKey: "recordTypeCode") as? Int16 == kind.rawValue else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            context.delete(row)
        }
    }

    private static func revokeUnconsumedParentLockCapabilities(
        parentOperationID: OperationID,
        context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchBatchSize = 128
        request.predicate = NSPredicate(format: "recordTypeCode == %d", JournalRecordKind.parentLockCapability.rawValue)
        for row in try context.fetch(request) {
            guard let key = row.value(forKey: "keyFingerprint") as? String else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            let capability = try validateJournalStorageRow(
                row, key: key, kind: .parentLockCapability, as: JournalStoredParentLockCapability.self
            )
            if capability.parentOperationID == parentOperationID && !capability.consumed {
                context.delete(row)
            }
        }
    }

    private static func recoverySnapshot(
        for command: JournalCommand,
        fallback: OperationSnapshot?
    ) throws -> OperationSnapshot {
        switch command {
        case .admit(_, let initial), .admitBackupChild(_, let initial, _): return initial
        case .transition(_, _, let committed): return committed
        case .commitOutcome(let event, _):
            guard let snapshot = event.terminalSnapshot else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: Self.journalIdentity(command))
            }
            return snapshot
        case .authorizeBackupChild, .saveRecoveryProposal, .publishOutbox, .read:
            guard let fallback else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: Self.journalIdentity(command))
            }
            return fallback
        }
    }

    private static func loadJournalOperationBindings(
        _ operation: OperationIdentity,
        installationID: InstallationID,
        maximumRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> JournalStoredOperationBindings? {
        let key = operationBindingKey(operation)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation)
        }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.journalOperationBinding.rawValue,
              row.value(forKey: "codecVersion") as? Int64 == 1,
              let rowRevision = parseRevision(row.value(forKey: "recordRevision")),
              rowRevision > 0, rowRevision <= maximumRevision,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        let rowOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        guard scope.installationID == installationID, rowOperation == operation,
              try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              try PrivatePersistenceKey.encode(rowOperation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let value = try RecoveryRecordCodec.decode(
            JournalStoredOperationBindings.self,
            from: payload,
            kind: .journalOperationBinding,
            key: key
        )
        try value.validate()
        guard value.operation == operation, value.scope == scope, value.generations == generations,
              rowRevision <= value.appliedStoreRevision,
              value.appliedStoreRevision <= maximumRevision else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        return value
    }

    private static func loadJournalEventObligations(
        _ operation: OperationIdentity,
        revision: UInt64,
        installationID: InstallationID,
        maximumRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> JournalStoredEventObligations? {
        guard revision > 0 else { throw PrivateStoreFailure.make(.invalidInput, operation: operation) }
        let key = eventObligationKey(operation, revision: revision)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation)
        }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == RecoveryRecordKind.eventConsumerObligation.rawValue,
              row.value(forKey: "codecVersion") as? Int64 == 1,
              let rowRevision = parseRevision(row.value(forKey: "recordRevision")),
              rowRevision > 0, rowRevision <= maximumRevision,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        let rowOperation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        guard scope.installationID == installationID, rowOperation == operation,
              try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              try PrivatePersistenceKey.encode(rowOperation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let value = try RecoveryRecordCodec.decode(
            JournalStoredEventObligations.self,
            from: payload,
            kind: .eventConsumerObligation,
            key: key
        )
        try value.validate()
        guard value.operation == operation, value.scope == scope, value.generations == generations,
              value.eventRevision == revision, rowRevision <= value.appliedStoreRevision,
              value.appliedStoreRevision <= maximumRevision else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        return value
    }

    private static func validateOperationBinding(
        _ binding: JournalStoredOperationBindings,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws {
        guard let stored = try fetchJournalRecord(
            key: JournalStorageCodec.operationKey(installationID, binding.operation.operationID),
            kind: .operation,
            as: JournalStoredOperation.self,
            context: context
        ) else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: binding.operation, scope: binding.scope)
        }
        let snapshot = try JournalStorageCodec.snapshot(from: stored.snapshot)
        guard stored.operationID == binding.operation.operationID,
              snapshot.operationID == binding.operation.operationID,
              snapshot.attemptID == binding.operation.attemptID,
              snapshot.scope == binding.scope, snapshot.generations == binding.generations,
              OperationOwner(rawValue: stored.owner) != nil,
              binding.owner == stored.owner,
              stored.scope == binding.scope, stored.generations == binding.generations,
              binding.operationRevision <= snapshot.revision.rawValue,
              binding.operationRevision != snapshot.revision.rawValue
                || binding.operationState == snapshot.state.rawValue else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: binding.operation, scope: binding.scope)
        }
    }

    private static func validateEventObligations(
        _ obligations: JournalStoredEventObligations,
        installationID: InstallationID,
        in context: NSManagedObjectContext
    ) throws {
        let eventRevision = EventSequence(rawValue: obligations.eventRevision)
        guard let storedEvent = try fetchJournalRecord(
            key: JournalStorageCodec.eventKey(obligations.operation.operationID, eventRevision),
            kind: .committedEvent,
            as: JournalStoredCommittedEvent.self,
            context: context
        ) else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: obligations.operation, scope: obligations.scope)
        }
        let event = try JournalStorageCodec.committedEvent(from: storedEvent.archive)
        let eventOperation = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        guard eventOperation == obligations.operation,
              event.committedRevision.rawValue == obligations.eventRevision,
              event.owner.rawValue == storedEvent.owner,
              obligations.owner == storedEvent.owner,
              event.generations == obligations.generations,
              storedEvent.scope == obligations.scope,
              storedEvent.generations == obligations.generations,
              obligations.scope.installationID == installationID,
              event.terminalSnapshot.map({
                  $0.scope == obligations.scope && $0.generations == obligations.generations
              }) ?? true else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: obligations.operation, scope: obligations.scope)
        }
    }

    private static func matchesResolutionRequest(
        _ stored: JournalStoredHoldResolution,
        request: RecoveryHoldResolutionRequest,
        operation: OperationIdentity,
        consumer: String?,
        eventRevision: UInt64?,
        authority: VerifiedOwnerHoldResolutionAuthority?
    ) throws -> Bool {
        guard let authority,
              authority.covers(request),
              authority.registrationID == stored.authorityRegistrationID,
              authority.instanceID == stored.authorityInstanceID,
              authority.registrationRevision == stored.authorityRegistrationRevision else {
            return false
        }
        guard stored.resolutionAttemptID == request.resolutionAttemptID,
              stored.resource == JournalRecoveryResourceArchive(request.resource),
              stored.consumer == consumer,
              stored.owner == request.owner.rawValue,
              stored.scope == request.resource.key.partition.scope,
              stored.expectedStoreRevision == request.expectedStoreRevision.value else {
            return false
        }
        let expectedAuthorizationDigest = try JournalStoredHoldResolution.authorizationDigest(
            request: request,
            registrationID: stored.authorityRegistrationID,
            instanceID: stored.authorityInstanceID,
            registrationRevision: stored.authorityRegistrationRevision,
            inventoryAttestationID: stored.inventoryAttestationID,
            inventoryRevision: stored.inventoryRevision,
            inventoryDigest: stored.inventoryDigest
        )
        guard expectedAuthorizationDigest == stored.authorizationDigest else { return false }
        switch request.subject {
        case .operation(let requestedOperation):
            return requestedOperation == operation && consumer == nil && eventRevision == nil
        case .event(let requestedOperation, let revision, let requestedConsumer):
            return requestedOperation == operation && revision.rawValue > 0
                && revision.rawValue == eventRevision
                && requestedConsumer.rawValue == consumer
        }
    }

    private static func makeHoldResolution(
        request: RecoveryHoldResolutionRequest,
        authority: VerifiedOwnerHoldResolutionAuthority,
        consumer: String?,
        appliedStoreRevision: UInt64
    ) throws -> JournalStoredHoldResolution {
        guard authority.covers(request), appliedStoreRevision > request.expectedStoreRevision.value,
              let inventory = authority.inventoryEvidence,
              let authorizationDigest = authority.authorizationDigest else {
            throw PrivateStoreFailure.make(.userRejected, scope: request.resource.key.partition.scope)
        }
        return JournalStoredHoldResolution(
            version: 1,
            resource: JournalRecoveryResourceArchive(request.resource),
            consumer: consumer,
            resolutionAttemptID: request.resolutionAttemptID,
            owner: request.owner.rawValue,
            scope: request.resource.key.partition.scope,
            expectedStoreRevision: request.expectedStoreRevision.value,
            appliedStoreRevision: appliedStoreRevision,
            authorityRegistrationID: authority.registrationID,
            authorityInstanceID: authority.instanceID,
            authorityRegistrationRevision: authority.registrationRevision,
            inventoryAttestationID: inventory.attestationID,
            inventoryRevision: inventory.revision,
            inventoryDigest: inventory.digest,
            authorizationDigest: authorizationDigest
        )
    }

    private static func requireUnreserved(
        _ resource: RecoveryResource,
        operation: OperationIdentity,
        recovery: RecoveryRows
    ) throws {
        let identity = try RecoveryPhysicalResourceIdentity.from(resource)
        guard !recovery.identities.contains(where: { $0.conflicts(with: identity) }) else {
            throw PrivateStoreFailure.make(.userRejected, operation: operation, scope: resource.key.partition.scope)
        }
    }

    private static func operationBindingKey(_ operation: OperationIdentity) -> String {
        RecoveryRecordCodec.key(
            kind: .journalOperationBinding,
            identity: "\(operation.operationID.rawValue.uuidString.lowercased())|\(operation.attemptID.rawValue.uuidString.lowercased())"
        )
    }

    private static func eventObligationKey(_ operation: OperationIdentity, revision: UInt64) -> String {
        RecoveryRecordCodec.key(
            kind: .eventConsumerObligation,
            identity: "\(operation.operationID.rawValue.uuidString.lowercased())|\(operation.attemptID.rawValue.uuidString.lowercased())|\(revision)"
        )
    }

    private static func fetchJournalRecoveryRecord<T: Codable & Sendable>(
        _ type: T.Type,
        kind: RecoveryRecordKind,
        key: String,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        operation expectedOperation: OperationIdentity,
        maximumRevision: UInt64,
        context: NSManagedObjectContext
    ) throws -> T? {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: expectedOperation, scope: expectedScope)
        }
        guard let row = rows.first else { return nil }
        guard row.value(forKey: "keyFingerprint") as? String == key,
              row.value(forKey: "ownerCode") as? Int16 == Int16.min,
              row.value(forKey: "recordTypeCode") as? Int16 == kind.rawValue,
              row.value(forKey: "codecVersion") as? Int64 == 1,
              let rawRevision = row.value(forKey: "recordRevision") as? String,
              let revision = parseRevision(rawRevision), revision > 0, revision <= maximumRevision,
              let scopeData = row.value(forKey: "scopeData") as? Data,
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let operationData = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data,
              payload.count <= RecoveryRecordCodec.maximumBytes else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: expectedOperation, scope: expectedScope)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeData)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData)
        guard scope == expectedScope, generations == expectedGenerations, operation == expectedOperation,
              try PrivatePersistenceKey.encode(scope) == scopeData,
              try PrivatePersistenceKey.encode(generations) == generationsData,
              try PrivatePersistenceKey.encode(operation) == operationData else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: expectedOperation, scope: expectedScope)
        }
        let value = try RecoveryRecordCodec.decode(type, from: payload, kind: kind, key: key)
        if let binding = value as? JournalStoredOperationBindings,
           binding.appliedStoreRevision < revision {
            throw PrivateStoreFailure.make(.integrityFailure, operation: expectedOperation, scope: expectedScope)
        }
        if let obligations = value as? JournalStoredEventObligations,
           obligations.appliedStoreRevision < revision {
            throw PrivateStoreFailure.make(.integrityFailure, operation: expectedOperation, scope: expectedScope)
        }
        return value
    }

    private static func writeJournalRecoveryRecord<T: Codable & Sendable>(
        _ value: T,
        kind: RecoveryRecordKind,
        key: String,
        scope: Scope,
        generations: ContextGenerations,
        operation: OperationIdentity,
        revision: UInt64,
        context: NSManagedObjectContext
    ) throws {
        guard revision > 0 else {
            throw PrivateStoreFailure.make(.invariantViolation, operation: operation, scope: scope)
        }
        let payload = try RecoveryRecordCodec.encode(value, kind: kind, key: key)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.fetchLimit = 2
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        let rows = try context.fetch(request)
        guard rows.count <= 1 else {
            throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let row: NSManagedObject
        if let existing = rows.first {
            guard existing.value(forKey: "ownerCode") as? Int16 == Int16.min,
                  existing.value(forKey: "recordTypeCode") as? Int16 == kind.rawValue,
                  existing.value(forKey: "codecVersion") as? Int64 == 1,
                  let rawRecordRevision = existing.value(forKey: "recordRevision") as? String,
                  let existingRevision = parseRevision(rawRecordRevision),
                  existingRevision > 0, existingRevision < revision,
                  let scopeData = existing.value(forKey: "scopeData") as? Data,
                  let generationsData = existing.value(forKey: "generationsData") as? Data,
                  let operationData = existing.value(forKey: "operationData") as? Data,
                  let existingPayload = existing.value(forKey: "payload") as? Data,
                  try PrivatePersistenceKey.decode(Scope.self, from: scopeData) == scope,
                  try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData) == generations,
                  try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData) == operation else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: scope)
            }
            let previous = try RecoveryRecordCodec.decode(T.self, from: existingPayload, kind: kind, key: key)
            if let previous = previous as? JournalStoredOperationBindings {
                try previous.validate()
                guard previous.operation == operation, previous.scope == scope,
                      previous.generations == generations,
                      existingRevision <= previous.appliedStoreRevision else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
            } else if let previous = previous as? JournalStoredEventObligations {
                try previous.validate()
                guard previous.operation == operation, previous.scope == scope,
                      previous.generations == generations,
                      existingRevision <= previous.appliedStoreRevision else {
                    throw PrivateStoreFailure.make(.integrityFailure, operation: operation, scope: scope)
                }
            }
            row = existing
        } else {
            row = NSManagedObject(entity: try entity(named: "OwnerRecord", in: context), insertInto: context)
        }
        row.setValue(key, forKey: "keyFingerprint")
        row.setValue(Int16.min, forKey: "ownerCode")
        row.setValue(kind.rawValue, forKey: "recordTypeCode")
        row.setValue(try PrivatePersistenceKey.encode(scope), forKey: "scopeData")
        row.setValue(try PrivatePersistenceKey.encode(generations), forKey: "generationsData")
        row.setValue(try PrivatePersistenceKey.encode(operation), forKey: "operationData")
        row.setValue(String(revision), forKey: "recordRevision")
        row.setValue(Int64(1), forKey: "codecVersion")
        row.setValue(payload, forKey: "payload")
    }

    private static func persistJournalRecoveryMetadata(
        _ recovery: JournalRecoveryMetadata,
        command: JournalCommand,
        owner: OperationOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        operationRevision: UInt64,
        operationState: OperationState,
        recordRevision: UInt64,
        appliedStoreRevision: UInt64,
        context: NSManagedObjectContext
    ) throws {
        try recovery.validate(command: command, owner: owner)
        let bindingKey = operationBindingKey(operation)
        switch recovery.operationResources {
        case .unchanged:
            if let existing = try fetchJournalRecoveryRecord(
                JournalStoredOperationBindings.self, kind: .journalOperationBinding, key: bindingKey,
                scope: scope, generations: generations, operation: operation,
                maximumRevision: appliedStoreRevision, context: context
            ) {
                try existing.validate()
                let updated = JournalStoredOperationBindings(
                    version: existing.version,
                    operation: operation, owner: owner.rawValue, scope: scope, generations: generations,
                    operationRevision: operationRevision, operationState: operationState.rawValue,
                    appliedStoreRevision: appliedStoreRevision, state: existing.state,
                    resolutionAttemptID: existing.resolutionAttemptID,
                    resources: existing.resources,
                    resolutions: existing.resolutions
                )
                try updated.validate()
                try writeJournalRecoveryRecord(updated, kind: .journalOperationBinding, key: bindingKey,
                                               scope: scope, generations: generations, operation: operation,
                                               revision: recordRevision, context: context)
            }
        case .resourceFree:
            let record = JournalStoredOperationBindings(
                version: JournalStoredOperationBindings.currentVersion,
                operation: operation, owner: owner.rawValue, scope: scope, generations: generations,
                operationRevision: operationRevision, operationState: operationState.rawValue,
                appliedStoreRevision: appliedStoreRevision, state: .resourceFree, resources: []
            )
            try record.validate()
            try writeJournalRecoveryRecord(record, kind: .journalOperationBinding, key: bindingKey,
                                           scope: scope, generations: generations, operation: operation,
                                           revision: recordRevision, context: context)
        case .replace(let resources):
            let ordered = resources.map(JournalRecoveryResourceArchive.init).sorted { $0.stableIdentity < $1.stableIdentity }
            let record = JournalStoredOperationBindings(
                version: JournalStoredOperationBindings.currentVersion,
                operation: operation, owner: owner.rawValue, scope: scope, generations: generations,
                operationRevision: operationRevision, operationState: operationState.rawValue,
                appliedStoreRevision: appliedStoreRevision, state: .bound, resources: ordered
            )
            try record.validate()
            try writeJournalRecoveryRecord(record, kind: .journalOperationBinding, key: bindingKey,
                                           scope: scope, generations: generations, operation: operation,
                                           revision: recordRevision, context: context)
        }

        switch recovery.eventResources {
        case .notApplicable, .preserve:
            break
        case .resourceFree, .holds:
            guard let event = committedEventIdentity(command) else {
                throw PrivateStoreFailure.make(.invalidInput, operation: operation, scope: scope)
            }
            let state: JournalStoredEventObligationState
            let obligations: [JournalStoredEventObligation]
            switch recovery.eventResources {
            case .resourceFree:
                state = .resourceFree
                obligations = []
            case .holds(let holds):
                state = .mapped
                obligations = holds.map(JournalStoredEventObligation.init).sorted {
                    "\($0.resource.stableIdentity):\($0.consumer)" < "\($1.resource.stableIdentity):\($1.consumer)"
                }
            case .notApplicable, .preserve:
                throw PrivateStoreFailure.make(.invariantViolation, operation: operation, scope: scope)
            }
            let record = JournalStoredEventObligations(
                version: JournalStoredEventObligations.currentVersion,
                operation: event.operation, owner: owner.rawValue, scope: event.scope,
                generations: event.generations, eventRevision: event.revision,
                appliedStoreRevision: appliedStoreRevision, state: state, obligations: obligations
            )
            try record.validate()
            let key = eventObligationKey(event.operation, revision: event.revision)
            try writeJournalRecoveryRecord(record, kind: .eventConsumerObligation, key: key,
                                           scope: event.scope, generations: event.generations,
                                           operation: event.operation, revision: recordRevision, context: context)
        }
    }

    private static func committedEventIdentity(
        _ command: JournalCommand
    ) -> (operation: OperationIdentity, scope: Scope, generations: ContextGenerations, revision: UInt64)? {
        switch command {
        case .transition(_, _, let committed):
            return (OperationIdentity(operationID: committed.operationID, attemptID: committed.attemptID),
                    committed.scope, committed.generations, committed.revision.rawValue)
        case .commitOutcome(let event, _):
            guard let snapshot = event.terminalSnapshot else { return nil }
            return (OperationIdentity(operationID: event.operationID, attemptID: event.attemptID),
                    snapshot.scope, snapshot.generations, event.committedRevision.rawValue)
        default:
            return nil
        }
    }

    private static func validateDuplicateJournalRecoveryMetadata(
        _ recovery: JournalRecoveryMetadata?,
        command: JournalCommand,
        owner: OperationOwner,
        operation: OperationIdentity,
        snapshot: OperationSnapshot?,
        context: NSManagedObjectContext
    ) throws {
        guard let recovery else { return }
        try recovery.validate(command: command, owner: owner)
        let bindingKey = operationBindingKey(operation)
        switch recovery.operationResources {
        case .unchanged:
            break
        case .resourceFree, .replace:
            guard let snapshot else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: operation)
            }
            guard let current = try fetchJournalRecoveryRecord(
                JournalStoredOperationBindings.self, kind: .journalOperationBinding, key: bindingKey,
                scope: snapshot.scope, generations: snapshot.generations, operation: operation,
                maximumRevision: UInt64.max, context: context
            ) else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: snapshot.scope)
            }
            try current.validate()
            switch recovery.operationResources {
            case .resourceFree:
                guard current.state == .resourceFree else { throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: snapshot.scope) }
            case .replace(let resources):
                let expected = Set(resources.map(JournalRecoveryResourceArchive.init))
                guard current.state == .bound, Set(current.resources) == expected else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: snapshot.scope)
                }
            case .unchanged:
                break
            }
        }

        switch recovery.eventResources {
        case .notApplicable, .preserve:
            break
        case .resourceFree, .holds:
            guard let event = committedEventIdentity(command),
                  let current = try fetchJournalRecoveryRecord(
                    JournalStoredEventObligations.self, kind: .eventConsumerObligation,
                    key: eventObligationKey(event.operation, revision: event.revision),
                    scope: event.scope, generations: event.generations, operation: event.operation,
                    maximumRevision: UInt64.max, context: context
                  ) else {
                throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: snapshot?.scope)
            }
            try current.validate()
            switch recovery.eventResources {
            case .resourceFree:
                guard current.state == .resourceFree else { throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: event.scope) }
            case .holds(let holds):
                let expected = Set(holds.map(JournalStoredEventObligation.init))
                guard current.state == .mapped, Set(current.obligations) == expected else {
                    throw PrivateStoreFailure.make(.staleGeneration, operation: operation, scope: event.scope)
                }
            case .notApplicable, .preserve:
                break
            }
        }
    }

    static func encodeJournalSnapshot(_ value: OperationSnapshot) throws -> Data {
        try PrivateOwnerRecordCodec.encode(.operation(value)).data
    }

    static func decodeJournalSnapshot(_ bytes: Data) throws -> OperationSnapshot {
        guard bytes.count <= maximumEncodedRecordBytes else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard case .operation(let value) = try PrivateOwnerRecordCodec.decode(typeCode: 16, version: 1, payload: bytes) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return value
    }

    static func encodeJournalInstalledRecord(_ value: InstalledApplicationRecord) throws -> Data {
        try PrivateOwnerRecordCodec.encode(.installedApplication(value)).data
    }

    static func decodeJournalInstalledRecord(_ bytes: Data) throws -> InstalledApplicationRecord {
        guard bytes.count <= maximumEncodedRecordBytes else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard case .installedApplication(let value) = try PrivateOwnerRecordCodec.decode(typeCode: 11, version: 1, payload: bytes) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return value
    }
}

private extension ConfigurationGenerationCommitWitness {
    func matches(_ batch: OwnerMutationBatch, ledger: PrivateCommitLedger) -> Bool {
        scope == batch.scope && generations == batch.generations
            && batchID == ledger.batchID && scopedRevision == ledger.resultingRevision && mutationDigest == ledger.mutationDigest
    }
}

/// M03 and M10 issue the handle inside Infrastructure. App composition can forward it
/// to the shared writer but cannot construct an authority or a generation readback.
@_spi(PrivateStore) public struct ApplicationGenerationOwnerRegistration: Sendable {
    let authority: any ConfigurationGenerationOwnerAuthority

    init(authority: any ConfigurationGenerationOwnerAuthority) {
        self.authority = authority
    }
}

struct ConfigurationGenerationCheckpoint: Sendable {
    let storeRevision: StoreRevision
    let state: ConfigurationGenerationAdmissionState
    let committedReceipts: [ConfigurationGenerationReceipt]
}

/// Live tickets are deliberately not codable. The writer returns them only after a known save.
struct ConfigurationGenerationPreparation: Sendable, CustomDebugStringConvertible {
    let intent: ConfigurationGenerationIntent
    fileprivate let registrationToken: UUID
    fileprivate let deadline: MonotonicDeadline

    var debugDescription: String { "ConfigurationGenerationPreparation(<redacted>)" }
}

struct ConfigurationGenerationDispatch: Sendable, CustomDebugStringConvertible {
    let intent: ConfigurationGenerationIntent
    fileprivate let registrationToken: UUID
    fileprivate let revision: UInt64
    fileprivate let deadline: MonotonicDeadline

    var debugDescription: String { "ConfigurationGenerationDispatch(<redacted>)" }
}

private struct RegisteredConfigurationGenerationAuthority: Sendable {
    let identity: ConfigurationGenerationRegistration
    let token: UUID
    let adapter: any ConfigurationGenerationOwnerAuthority
    let storeAuthority: StoreMigrationAuthority

    func readback(_ intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        guard identity.owner == intent.registration.owner,
              identity.authorityID == intent.registration.authorityID else {
            throw ConfigurationGenerationAdmissionStorage.failure(.userRejected)
        }
        do {
            let readback = try await adapter.readback(of: intent)
            guard !Task.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.cancelled) }
            switch readback {
            case .unavailable, .partial:
                throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
            case .unknown:
                throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome)
            case .notStarted, .committed:
                return readback
            }
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw ConfigurationGenerationAdmissionStorage.failure(.cancelled)
        } catch {
            throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
        }
    }
}

/// Core Data invokes its callback on the private queue. Carry task cancellation to that queue
/// until the save starts. Cancellation after that boundary cannot undo an accepted save.
private final class ConfigurationGenerationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() { lock.withLock { cancelled = true } }
}

extension PrivateStore {
    /// M01 supplies actual M03/M10 authority. This store never creates or infers one.
    func registerConfigurationGenerationAuthority(_ adapter: any ConfigurationGenerationOwnerAuthority) async throws -> UUID {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        guard case .ready = readiness,
              openedSchema.map({ Self.supportsConfigurationRegistry($0.version) }) == true,
              let storeAuthority, storeAuthority.isHeld, !Task.isCancelled else {
            await gate.release()
            throw ConfigurationGenerationAdmissionStorage.failure(Task.isCancelled ? .cancelled : .unavailable)
        }
        let token = await gate.registerConfigurationGenerationAuthority(
            adapter, for: processStoreIdentity, storeAuthority: storeAuthority
        )
        await gate.release()
        return token
    }

    /// Restore the durable generation lane and revalidate the exact producer receipts for
    /// startup. An unresolved intent is observed, never submitted or replayed here.
    @_spi(PrivateStore) public func observeApplicationWriterAdmission(schema: StoreSchema) async throws -> Bool {
        let revision = try await recoveryStoreRevision(schema: schema)
        do {
            _ = try await prepareConfigurationGenerationAdmission(at: revision, scope: revision.scope,
                generations: revision.generations, requireBothOwners: true)
            return true
        } catch let failure as Failure where [.unavailable, .staleGeneration, .unknownOutcome, .userRejected].contains(failure.code) {
            return false
        }
    }

    @_spi(PrivateStore) public func registerApplicationGenerationOwner(
        _ registration: ApplicationGenerationOwnerRegistration
    ) async throws -> UUID {
        try await registerConfigurationGenerationAuthority(registration.authority)
    }

    func configurationGenerationCheckpoint() async throws -> ConfigurationGenerationCheckpoint {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let (schema, context) = try configurationGenerationWriter()
            let installationID = self.installationID
            let checkpoint = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                let state = try ConfigurationGenerationAdmissionStorage.read(
                    schema: schema, installation: installationID, storeRevision: revision, in: context
                )
                return try ConfigurationGenerationCheckpoint(
                    storeRevision: StoreRevision(
                        schemaID: schema.id, schemaVersion: schema.version, scope: Scope(installationID: installationID),
                        generations: ContextGenerations(), value: revision
                    ),
                    state: state,
                    committedReceipts: ConfigurationGenerationAdmissionStorage.committedReceipts(
                        in: state, schema: schema, context: context
                    )
                )
            }
            await gate.release()
            return checkpoint
        } catch {
            await gate.release()
            throw error
        }
    }

    func beginConfigurationGenerationTransition(
        _ intent: ConfigurationGenerationIntent, registrationToken: UUID, deadline: MonotonicDeadline
    ) async throws -> ConfigurationGenerationPreparation {
        let (schema, _) = try configurationGenerationWriter()
        try intent.validate(schema: schema, installation: installationID)
        guard intent.writerVersion == schema.version,
              !deadline.isExpired(at: clock.now()) else {
            throw ConfigurationGenerationAdmissionStorage.failure(.deadlineExceeded)
        }
        let authority = try await configurationGenerationAuthority(registrationToken)
        guard authority.identity == intent.registration else {
            throw ConfigurationGenerationAdmissionStorage.failure(.userRejected)
        }
        let evidence = try await authority.readback(intent)
        guard case .notStarted(let digest, let previous, let observation) = evidence,
              try digest == intent.digest(), previous == intent.previous,
              PrivatePersistenceKey.isFingerprint(observation) else {
            throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
        }
        try await mutateConfigurationGeneration(
            registrationToken: registrationToken, deadline: deadline
        ) { state, revision, context, schema in
            guard state.pending == nil,
                  intent.expectedStoreRevision == revision - 1,
                  intent.expectedAdmissionRevision == state.admissionRevision,
                  try ConfigurationGenerationAdmissionStorage.receipt(
                      of: intent.operation.attemptID, schema: schema, installation: state.installationID,
                      maximumRevision: revision - 1, in: context
                  ) == nil else { throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration) }
            let last = try ConfigurationGenerationAdmissionStorage.committedReceipts(in: state, schema: schema, context: context)
                .first { $0.intent.registration.owner == intent.registration.owner }
            if let last, last.intent.proposed != intent.previous {
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            try ConfigurationGenerationAdmissionStorage.validateAccountGenerationLineage(
                for: intent, schema: schema, maximumRevision: revision - 1, in: context
            )
            _ = try Self.validateAccountSelectionRows(intent, schema: schema, in: context)
            state.pending = ConfigurationGenerationPending(intent: intent, phase: .pending)
            return .write(())
        }
        guard !Task.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.cancelled) }
        return ConfigurationGenerationPreparation(intent: intent, registrationToken: registrationToken, deadline: deadline)
    }

    func dispatchConfigurationGenerationTransition(
        _ preparation: ConfigurationGenerationPreparation
    ) async throws -> ConfigurationGenerationDispatch {
        let revision = try await mutateConfigurationGeneration(
            registrationToken: preparation.registrationToken, deadline: preparation.deadline
        ) { state, next, _, _ in
            guard var pending = state.pending, pending.intent == preparation.intent,
                  pending.phase == .pending, state.recordedAtStoreRevision == next - 1 else {
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            pending.phase = .dispatched
            pending.dispatchRevision = next
            state.pending = pending
            return .write(next)
        }
        guard !Task.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome) }
        return ConfigurationGenerationDispatch(
            intent: preparation.intent, registrationToken: preparation.registrationToken,
            revision: revision, deadline: preparation.deadline
        )
    }

    func commitConfigurationGenerationOwner(
        _ batch: OwnerMutationBatch, expectedRevision: StoreRevision, dispatch: ConfigurationGenerationDispatch,
        accountImport: AccountImportAdmission? = nil
    ) async throws -> CommitReceipt {
        try await commit(batch, expectedRevision: expectedRevision, configuration: nil,
                         generationDispatch: dispatch, accountImportAdmission: accountImport)
    }

    func markConfigurationGenerationUnknown(
        _ intent: ConfigurationGenerationIntent, registrationToken: UUID
    ) async throws {
        let authority = try await configurationGenerationAuthority(registrationToken)
        guard authority.identity.owner == intent.registration.owner,
              authority.identity.authorityID == intent.registration.authorityID else {
            throw ConfigurationGenerationAdmissionStorage.failure(.userRejected)
        }
        try await mutateConfigurationGeneration(registrationToken: registrationToken) { state, _, _, _ in
            guard var pending = state.pending, pending.intent == intent, pending.phase != .pending else {
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            if pending.phase == .unknown { return .read(()) }
            pending.phase = .unknown
            state.pending = pending
            return .write(())
        }
    }

    /// Exact recorded receipts reconcile read-only. A new completion must prove the pending
    /// intent and owner CAS witness again, even after an unknown response or process restart.
    func reconcileConfigurationGenerationTransition(
        _ intent: ConfigurationGenerationIntent, registrationToken: UUID
    ) async throws -> ConfigurationGenerationReceipt {
        let authority = try await configurationGenerationAuthority(registrationToken)
        guard authority.identity.owner == intent.registration.owner,
              authority.identity.authorityID == intent.registration.authorityID else {
            throw ConfigurationGenerationAdmissionStorage.failure(.userRejected)
        }
        let checkpoint = try await configurationGenerationCheckpoint()
        let pending = checkpoint.state.pending
        // An exact terminal retry has no authority to mutate, even when a later attempt is active.
        let evidence: ConfigurationGenerationReadback? = pending?.intent == intent ? try await authority.readback(intent) : nil
        return try await mutateConfigurationGeneration(registrationToken: registrationToken) { state, revision, context, schema in
            if let prior = try ConfigurationGenerationAdmissionStorage.receipt(
                of: intent.operation.attemptID, schema: schema, installation: state.installationID,
                maximumRevision: revision - 1, in: context
            ) {
                guard prior.intent == intent else { throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration) }
                return .read(prior)
            }

            guard let current = state.pending, current == pending, current.intent == intent, let evidence else {
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            let digest = try intent.digest()
            let witness: ConfigurationGenerationCommitWitness?
            let observation: String
            switch evidence {
            case .notStarted(let observedIntent, let previous, let observedDigest)
                    where (current.phase == .pending || (intent.localAccountCAS == true && current.ownerCommit == nil))
                        && observedIntent == digest && previous == intent.previous:
                witness = nil
                observation = observedDigest
            case .committed(let observedIntent, let proposed, let commit, let observedDigest)
                    where current.phase != .pending && observedIntent == digest && proposed == intent.proposed
                        && current.ownerCommit == commit:
                witness = commit
                observation = observedDigest
            default:
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            guard PrivatePersistenceKey.isFingerprint(observation) else {
                throw ConfigurationGenerationAdmissionStorage.failure(.integrityFailure)
            }
            if witness != nil {
                try ConfigurationGenerationAdmissionStorage.validateAccountGenerationLineage(
                    for: intent, schema: schema, maximumRevision: revision - 1, in: context
                )
            }
            // mutateConfigurationGeneration advances the control revision in the same save.
            let (admissionRevision, overflow) = state.admissionRevision.addingReportingOverflow(1)
            guard !overflow else { throw ConfigurationGenerationAdmissionStorage.failure(.invariantViolation) }
            let receipt = ConfigurationGenerationReceipt(
                intent: intent, ownerCommit: witness, observationDigest: observation,
                admissionRevision: admissionRevision, recordedAtStoreRevision: revision
            )
            try ConfigurationGenerationAdmissionStorage.insert(receipt, in: context)
            state.pending = nil
            if witness != nil, intent.accountSelection?.kind != .retireInactive {
                switch intent.registration.owner {
                case .accounts: state.accountsReceipt = intent.operation.attemptID
                case .devices: state.devicesReceipt = intent.operation.attemptID
                }
            }
            return .write(receipt)
        }
    }

    private func configurationGenerationAuthority(_ token: UUID) async throws -> RegisteredConfigurationGenerationAuthority {
        guard !Task.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.cancelled) }
        guard let authority = await PrivateStoreProcessGate.shared.configurationGenerationAuthority(
            token, store: processStoreIdentity
        ) else { throw ConfigurationGenerationAdmissionStorage.failure(.unavailable) }
        return authority
    }

    private func prepareConfigurationGenerationAdmission(
        at observedStoreRevision: StoreRevision, scope: Scope, generations: ContextGenerations,
        requireBothOwners: Bool = false
    ) async throws -> [UUID] {
        let checkpoint = try await configurationGenerationCheckpoint()
        guard checkpoint.storeRevision == observedStoreRevision else {
            throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
        }
        guard checkpoint.state.pending == nil else {
            throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
        }
        if requireBothOwners {
            let owners = Set(checkpoint.committedReceipts.map { $0.intent.registration.owner })
            guard owners == Set([.accounts, .devices]) else {
                throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
            }
        }
        var registrations: [UUID] = []
        for receipt in checkpoint.committedReceipts {
            guard let authority = await PrivateStoreProcessGate.shared.configurationGenerationAuthority(
                receipt.intent.registration.owner, store: processStoreIdentity
            ) else { throw ConfigurationGenerationAdmissionStorage.failure(.unavailable) }
            let readback = try await authority.readback(receipt.intent)
            guard try receipt.validates(readback),
                  receipt.intent.proposed.corroborates(generations, in: scope, owner: receipt.intent.registration.owner)
            else {
                throw ConfigurationGenerationAdmissionStorage.failure(.staleGeneration)
            }
            registrations.append(authority.token)
        }
        return registrations
    }

    private func configurationGenerationWriter() throws -> (StoreSchema, NSManagedObjectContext) {
        guard case .ready = readiness, let schema = openedSchema,
              Self.supportsConfigurationRegistry(schema.version), let context = writerContext else {
            throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
        }
        return (schema, context)
    }

    private enum ConfigurationGenerationChange<Value: Sendable>: Sendable {
        case read(Value), write(Value)
    }

    private func mutateConfigurationGeneration<Value: Sendable>(
        registrationToken: UUID,
        deadline: MonotonicDeadline? = nil,
        _ change: @escaping @Sendable (
            inout ConfigurationGenerationAdmissionState, UInt64, NSManagedObjectContext, StoreSchema
        ) throws -> ConfigurationGenerationChange<Value>
    ) async throws -> Value {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquireAdmissionBarrier()
        do {
            let (schema, context) = try configurationGenerationWriter()
            guard await gate.hasConfigurationGenerationAuthorities([registrationToken], store: processStoreIdentity) else {
                throw ConfigurationGenerationAdmissionStorage.failure(.unavailable)
            }
            let installationID = self.installationID
            let clock = self.clock
            let cancellation = ConfigurationGenerationCancellation()
            let fault = armedFault
            switch fault {
            case .diskFullBeforeSave, .saveFailedBeforeCommit, .unknownBeforeSave, .unknownAfterSave: armedFault = .none
            default: break
            }
            try applyFileProtectionIfPresent(phase: .beforeCommit)
            let (value, changed) = try await withTaskCancellationHandler {
                try await context.perform {
                    var saving = false
                    do {
                        guard !cancellation.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.cancelled) }
                        context.refreshAllObjects()
                        let revision = try Self.storeMetadataRevision(schema: schema, installationID: installationID, in: context)
                        let (next, overflow) = revision.addingReportingOverflow(1)
                        guard !overflow else { throw ConfigurationGenerationAdmissionStorage.failure(.invariantViolation) }
                        var state = try ConfigurationGenerationAdmissionStorage.read(
                            schema: schema, installation: installationID, storeRevision: revision, in: context
                        )
                        switch try change(&state, next, context, schema) {
                        case .read(let value):
                            return (value, false)
                        case .write(let value):
                            try state.advance(to: next)
                            try ConfigurationGenerationAdmissionStorage.write(state, in: context)
                            try Self.incrementStoreRevision(schema: schema, installationID: installationID, in: context)
                            guard !cancellation.isCancelled else { throw ConfigurationGenerationAdmissionStorage.failure(.cancelled) }
                            if let deadline, deadline.isExpired(at: clock.now()) {
                                throw ConfigurationGenerationAdmissionStorage.failure(.deadlineExceeded)
                            }
                            switch fault {
                            case .diskFullBeforeSave, .saveFailedBeforeCommit:
                                throw ConfigurationGenerationAdmissionStorage.failure(.persistenceFailure)
                            case .unknownBeforeSave:
                                throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome)
                            default: break
                            }
                            saving = true
                            try context.save()
                            if fault == .unknownAfterSave {
                                throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome)
                            }
                            return (value, true)
                        }
                    } catch {
                        context.rollback()
                        context.refreshAllObjects()
                        if saving { throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome) }
                        if let failure = error as? Failure { throw failure }
                        throw ConfigurationGenerationAdmissionStorage.failure(.persistenceFailure)
                    }
                }
            } onCancel: {
                cancellation.cancel()
            }
            if changed {
                do {
                    try applyFileProtectionIfPresent(phase: .afterCommit)
                } catch {
                    readiness = .unavailable(ConfigurationGenerationAdmissionStorage.failure(.persistenceFailure))
                    throw ConfigurationGenerationAdmissionStorage.failure(.unknownOutcome)
                }
            }
            await gate.release()
            return value
        } catch {
            await gate.release()
            if let failure = error as? Failure { throw failure }
            throw ConfigurationGenerationAdmissionStorage.failure(.persistenceFailure)
        }
    }
}

private struct PrivateStoreSystemClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

enum PrivateStoreFault: Equatable, Sendable {
    case none
    case lockedOnOpen
    case temporarilyUnavailableOnOpen
    case failProtectionBeforeOpen
    case failProtectionDuringOpen
    case failProtectionBeforeCommit
    case failProtectionAfterCommit
    case failProtectionOnReopen
    case diskFullBeforeSave
    case unknownBeforeSave
    case saveFailedBeforeCommit
    case failAfterFirstMutation
    case failAfterOutboxWrite
    case unknownAfterSave
    case metadataRevisionOverride(String?)
}

private enum PrivateStoreProtectionPhase: Equatable {
    case duringOpen
    case beforeCommit
    case afterCommit
    case reopen
}

private struct PrivateStoreOpenWaiter {
    let id: UUID
    let schema: StoreSchema
    let continuation: CheckedContinuation<StoreReadiness, Error>
}

private enum HistoricalClassificationTransactionOutcome: Sendable {
    case committed(HistoricalClassificationReceipt)
    case failed(Failure)
    case classificationFailure(HistoricalClassificationFailure)
}

private enum CleanupDispatchTransactionOutcome: Sendable {
    case committed(ResourceCleanupDispatchRecord, [RecoveryPhysicalResourceIdentity])
    case failed(Failure)
    case unknown(Failure)
}

enum PrivateStoreCleanupInvocationResult<Value: Sendable>: Sendable {
    case denied(Failure)
    case observed(Value)
    case uncertain(Failure)
}

/// Immutable fence view protected by an in-flight admission until the effect returns.
struct PrivateStoreResourceAdmission: Sendable {
    fileprivate let authority: StoreMigrationAuthority?
    fileprivate let fences: [RecoveryPhysicalResourceIdentity]
    fileprivate let revokedSigningKeys: [RecoveryPhysicalResourceIdentity]
    /// Only a PrivateStore-issued cleanup admission can name this exception. A generic
    /// resource admission never receives one, so ordinary writers remain fenced.
    fileprivate let reservedCleanupIdentity: RecoveryPhysicalResourceIdentity?

    func validate(
        _ identity: RecoveryPhysicalResourceIdentity?,
        scope: Scope,
        storage: RecoveryPhysicalResourceIdentity.Storage? = nil
    ) throws {
        let conflicts = fences.contains { reservation in
            guard reservation.installationID == scope.installationID else { return false }
            if let identity {
                let exactCleanupException = reservedCleanupIdentity == identity
                    && reservedCleanupIdentity == reservation
                return !exactCleanupException && identity.conflicts(with: reservation)
            }
            return storage == nil || reservation.storage == storage
        }
        if conflicts {
            throw PrivateStoreFailure.make(.userRejected, scope: scope, phase: .validating)
        }
    }

    func validateSigningKeyAccess(_ reference: SecretRef) throws {
        // The vault accepts some legacy signing scopes outside recovery inventory. Match the
        // physical key even when that scope does not produce a RecoveryPhysicalResourceIdentity.
        guard !revokedSigningKeys.contains(where: {
            $0.installationID == reference.scope.installationID && $0.resourceID == reference.id
        }) else {
            throw PrivateStoreFailure.make(.userRejected, scope: reference.scope, phase: .acquiring)
        }
    }

    /// Returns true when the current immutable admission snapshot fences this exact
    /// physical resource. Inventory uses this only to describe a protected entry; it
    /// never converts an observation into cleanup authority.
    func isReserved(_ identity: RecoveryPhysicalResourceIdentity) -> Bool {
        fences.contains { reservation in
            reservation.installationID == identity.installationID
                && identity.conflicts(with: reservation)
        }
    }

    var hasProtectedFileReservations: Bool {
        fences.contains { $0.storage == .files }
    }
}

actor PrivateStoreProcessGate {
    static let shared = PrivateStoreProcessGate()

    private struct ReservationState {
        var authorities: [StoreMigrationAuthority]
        var fences: [RecoveryPhysicalResourceIdentity]
        var revokedSigningKeys: [RecoveryPhysicalResourceIdentity]
        var isVerified: Bool
    }

    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var activeResourceAdmissions = 0
    private var admissionDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var reservationStates: [InstallationID: ReservationState] = [:]
    private var currentProcessTemporalIncarnations: [String: [String: PrivateTemporalRecordIncarnation]] = [:]
    private let committedEventChanges = CommittedEventChangeSignal()
    private var configurationGenerationAuthorities: [String: [ConfigurationGenerationOwner: RegisteredConfigurationGenerationAuthority]] = [:]

    fileprivate func registerConfigurationGenerationAuthority(
        _ adapter: any ConfigurationGenerationOwnerAuthority, for store: String, storeAuthority: StoreMigrationAuthority
    ) -> UUID {
        let identity = adapter.registration
        let token = UUID()
        // The lifecycle normally removes these when the coordinator closes. Prune deallocated
        // coordinators too, without retaining a stale registration for a subsequent open.
        configurationGenerationAuthorities = configurationGenerationAuthorities.compactMapValues { entries in
            let live = entries.filter { $0.value.storeAuthority.isHeld }
            return live.isEmpty ? nil : live
        }
        configurationGenerationAuthorities[store, default: [:]][identity.owner] = RegisteredConfigurationGenerationAuthority(
            identity: identity, token: token, adapter: adapter, storeAuthority: storeAuthority
        )
        return token
    }

    fileprivate func removeConfigurationGenerationAuthorities(for storeAuthority: StoreMigrationAuthority) {
        configurationGenerationAuthorities = configurationGenerationAuthorities.compactMapValues { entries in
            let others = entries.filter { $0.value.storeAuthority !== storeAuthority && $0.value.storeAuthority.isHeld }
            return others.isEmpty ? nil : others
        }
    }

    fileprivate func configurationGenerationAuthority(
        _ owner: ConfigurationGenerationOwner, store: String
    ) -> RegisteredConfigurationGenerationAuthority? {
        guard let registration = configurationGenerationAuthorities[store]?[owner],
              registration.storeAuthority.isHeld else { return nil }
        return registration
    }

    fileprivate func configurationGenerationAuthority(
        _ token: UUID, store: String
    ) -> RegisteredConfigurationGenerationAuthority? {
        configurationGenerationAuthorities[store]?.values.first { $0.token == token && $0.storeAuthority.isHeld }
    }

    fileprivate func hasConfigurationGenerationAuthorities(_ tokens: [UUID], store: String) -> Bool {
        tokens.allSatisfy { configurationGenerationAuthority($0, store: store) != nil }
    }


#if DEBUG
    private var queuedEntryObservers: [CheckedContinuation<Void, Never>] = []
    private var resourceDrainObservers: [CheckedContinuation<Void, Never>] = []
#endif

    func acquire() async {
        if !held {
            held = true
            return
        }
        await withCheckedContinuation {
            waiters.append($0)
#if DEBUG
            let observers = queuedEntryObservers
            queuedEntryObservers.removeAll()
            for observer in observers { observer.resume() }
#endif
        }
    }

    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Acquires the short process mutex and waits for already admitted resource operations to
    /// finish. The mutex remains held until `release`, preventing a new operation from entering
    /// between the drain and an authoritative store transition.
    func acquireAdmissionBarrier() async {
        await acquire()
        guard activeResourceAdmissions > 0 else { return }
        await withCheckedContinuation {
            admissionDrainWaiters.append($0)
#if DEBUG
            let observers = resourceDrainObservers
            resourceDrainObservers.removeAll()
            for observer in observers { observer.resume() }
#endif
        }
    }

    /// The M17 writer already holds the admission barrier while it revalidates the
    /// promoted M04 files. A second admission here would wait for that same writer.
    fileprivate func providerFileObservationFence(scope: Scope) throws -> PrivateStoreResourceAdmission {
        guard held, let state = reservationStates[scope.installationID], state.isVerified,
              state.authorities.contains(where: { $0.isHeld }) else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope, phase: .validating)
        }
        return PrivateStoreResourceAdmission(authority: nil, fences: state.fences,
            revokedSigningKeys: state.revokedSigningKeys, reservedCleanupIdentity: nil)
    }

    /// Converts the currently held short mutex into an in-flight resource admission. The
    /// operation no longer holds the mutex, so unrelated file locks and resource work can
    /// progress concurrently. Reservations and store transitions wait for this lease to drain.
    fileprivate func beginResourceAdmission(scope: Scope, requireLoaded: Bool) async throws -> PrivateStoreResourceAdmission {
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { throw PrivateStoreFailure.make(.cancelled, scope: scope, phase: .acquiring) }
        let state = reservationStates[scope.installationID]
        let authority = state?.authorities.first(where: { $0.isHeld })
        let lease: StoreMigrationAuthority?
        if let state, let authority {
            guard state.isVerified, let retained = try? authority.retainForResourceAdmission() else {
                throw PrivateStoreFailure.make(.unavailable, scope: scope, phase: .acquiring)
            }
            lease = retained
        } else {
            // Isolated adapter fixtures can run without a database. An unavailable or
            // previously fenced installation never turns into an unfenced fixture.
            guard !requireLoaded, state?.isVerified != false, state?.fences.isEmpty != false else {
                throw PrivateStoreFailure.make(.unavailable, scope: scope, phase: .acquiring)
            }
            lease = nil
        }
        activeResourceAdmissions += 1
        return PrivateStoreResourceAdmission(
            authority: lease, fences: state?.fences ?? [], revokedSigningKeys: state?.revokedSigningKeys ?? [],
            reservedCleanupIdentity: nil
        )
    }

    private func beginReservedCleanupAdmission(
        scope: Scope,
        identity: RecoveryPhysicalResourceIdentity,
        operation: OperationIdentity,
        authority: StoreMigrationAuthority
    ) async throws -> PrivateStoreResourceAdmission {
        await acquire()
        defer { release() }
        guard !Task.isCancelled else {
            throw PrivateStoreFailure.make(.cancelled, operation: operation, scope: scope,
                                           certainty: .cancelled, phase: .acquiring)
        }
        guard identity.installationID == scope.installationID,
              identity.scope == scope,
              let state = reservationStates[scope.installationID], state.isVerified,
              state.authorities.contains(where: { $0 === authority }), authority.isHeld,
              state.fences.contains(identity),
              let retained = try? authority.retainForResourceAdmission() else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope, phase: .acquiring)
        }
        activeResourceAdmissions += 1
        return PrivateStoreResourceAdmission(
            authority: retained, fences: state.fences, revokedSigningKeys: state.revokedSigningKeys,
            reservedCleanupIdentity: identity
        )
    }

    /// The only reserved-resource admission path. It is called by PrivateStore only after
    /// validating the exact durable executing receipt and its process-local authorization.
    func withReservedCleanupAdmission<Result: Sendable>(
        scope: Scope,
        identity: RecoveryPhysicalResourceIdentity,
        operation: OperationIdentity,
        authority: StoreMigrationAuthority,
        isolation: isolated (any Actor)? = #isolation,
        _ work: (PrivateStoreResourceAdmission) async throws -> Result
    ) async throws -> Result {
        let admission = try await beginReservedCleanupAdmission(
            scope: scope, identity: identity, operation: operation, authority: authority
        )
        do {
            let result = try await work(admission)
            await finishResourceAdmission(admission)
            return result
        } catch {
            await finishResourceAdmission(admission)
            throw error
        }
    }

    fileprivate func finishResourceAdmission(_ admission: PrivateStoreResourceAdmission) {
        admission.authority?.close()
        activeResourceAdmissions -= 1
        guard activeResourceAdmissions == 0 else { return }
        let waiters = admissionDrainWaiters
        admissionDrainWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    /// Run synchronous adapter work outside the short mutex while keeping the fence view and
    /// cross-process authority alive. Every exit drains the admission before returning.
    func withResourceAdmission<Result: Sendable>(
        scope: Scope,
        requireLoaded: Bool,
        isolation: isolated (any Actor)? = #isolation,
        _ work: (PrivateStoreResourceAdmission) throws -> Result
    ) async throws -> Result {
        let admission = try await beginResourceAdmission(scope: scope, requireLoaded: requireLoaded)
        do {
            let result = try work(admission)
            await finishResourceAdmission(admission)
            return result
        } catch {
            await finishResourceAdmission(admission)
            throw error
        }
    }

#if DEBUG
    func waitForQueuedEntryForTesting() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { queuedEntryObservers.append($0) }
    }

    func waitForResourceDrainForTesting() async {
        guard admissionDrainWaiters.isEmpty else { return }
        await withCheckedContinuation { resourceDrainObservers.append($0) }
    }
#endif

    func restoreReservations(
        for installationID: InstallationID,
        authority: StoreMigrationAuthority,
        identities: [RecoveryPhysicalResourceIdentity],
        revokedSigningKeys: [RecoveryPhysicalResourceIdentity]? = nil
    ) {
        let priorRevocations = reservationStates[installationID].flatMap { state in
            state.authorities.contains(where: { $0.rootURL == authority.rootURL }) ? state.revokedSigningKeys : nil
        } ?? []
        var authorities = reservationStates[installationID]?.authorities.filter {
            $0 !== authority && $0.isHeld && $0.rootURL == authority.rootURL
        } ?? []
        authorities.append(authority)
        reservationStates[installationID] = ReservationState(authorities: authorities, fences: identities,
            revokedSigningKeys: revokedSigningKeys ?? priorRevocations, isVerified: true)
    }

    func removeReservationAuthority(_ authority: StoreMigrationAuthority, for installationID: InstallationID) {
        guard var state = reservationStates[installationID],
              state.authorities.contains(where: { $0 === authority }) else { return }
        state.authorities.removeAll { $0 === authority || !$0.isHeld }
        reservationStates[installationID] = state.authorities.isEmpty ? nil : state
    }

    func requireReservationState(for installationID: InstallationID, authority: StoreMigrationAuthority) throws {
        guard let state = reservationStates[installationID], state.isVerified,
              state.authorities.contains(where: { $0 === authority }) else {
            throw PrivateStoreFailure.make(.unavailable, phase: .acquiring)
        }
    }

    func suspendReservations(for installationID: InstallationID) {
        reservationStates[installationID]?.isVerified = false
    }

    func observeCommittedEventChanges(for operationID: OperationID) async throws -> CommittedEventChangeSubscription {
        try await committedEventChanges.stream(for: operationID)
    }

    func detachCommittedEventChanges(_ subscriptionID: UUID) async {
        await committedEventChanges.remove(subscriptionID)
    }

    func signalCommittedEventChange(_ operationID: OperationID) async {
        await committedEventChanges.signal(operationID)
    }

#if DEBUG
    func committedEventChangeRegistrationCountForTesting(operationID: OperationID) async -> Int {
        await committedEventChanges.registrationCountForTesting(operationID: operationID)
    }

    func waitForCommittedEventChangeRegistrationForTesting(
        operationID: OperationID,
        atLeast count: Int
    ) async {
        await committedEventChanges.waitForRegistrationCountForTesting(operationID: operationID, atLeast: count)
    }

    func finishCommittedEventObserverForTesting(
        operationID: OperationID,
        registrationNumber: Int
    ) async {
        await committedEventChanges.finishObserverForTesting(
            operationID: operationID,
            registrationNumber: registrationNumber
        )
    }

    func waitForNoCommittedEventObserversForTesting(operationID: OperationID) async {
        await committedEventChanges.waitForNoSubscribersForTesting(operationID: operationID)
    }
#endif

    fileprivate func recordCurrentTemporalMutations(
        storeIdentity: String,
        mutations: [PrivateTemporalMutationUpdate]
    ) {
        var incarnations = currentProcessTemporalIncarnations[storeIdentity, default: [:]]
        for mutation in mutations {
            if let incarnation = mutation.incarnation {
                if incarnations.count >= 4_096, incarnations[mutation.keyFingerprint] == nil {
                    incarnations.removeAll(keepingCapacity: true)
                }
                incarnations[mutation.keyFingerprint] = incarnation
            } else {
                incarnations.removeValue(forKey: mutation.keyFingerprint)
            }
        }
        currentProcessTemporalIncarnations[storeIdentity] = incarnations
    }

    fileprivate func invalidateCurrentTemporalMutations(
        storeIdentity: String,
        mutations: [PrivateEncodedMutation]
    ) {
        var incarnations = currentProcessTemporalIncarnations[storeIdentity, default: [:]]
        for mutation in mutations {
            incarnations.removeValue(forKey: mutation.keyFingerprint)
        }
        currentProcessTemporalIncarnations[storeIdentity] = incarnations
    }

    fileprivate func temporalValidity(
        storeIdentity: String,
        incarnation: PrivateTemporalRecordIncarnation
    ) -> PrivateOwnerRecordFreshness {
        currentProcessTemporalIncarnations[storeIdentity]?[incarnation.keyFingerprint] == incarnation
            ? .currentProcess
            : .requiresRevalidation
    }

    func simulateProcessRestartForTesting(storeIdentity: String) {
        currentProcessTemporalIncarnations.removeValue(forKey: storeIdentity)
    }
}

private struct PrivateOwnerReadSnapshot: Sendable {
    let record: OwnerStoreRecord
    let quarantined: Bool
    let temporalIncarnation: PrivateTemporalRecordIncarnation
}

private struct PrivateTemporalMutationUpdate: Sendable {
    let keyFingerprint: String
    let incarnation: PrivateTemporalRecordIncarnation?
}

/// Hashes persisted row identity without exposing its DTO or protected references in diagnostics.
private struct PrivateTemporalRecordIncarnation: Equatable, Sendable {
    let keyFingerprint: String
    let ownerCode: Int16
    let scopeDigest: String
    let generationsDigest: String
    let recordRevision: UInt64
    let recordTypeCode: Int16
    let codecVersion: Int64
    let operationDigest: String
    let payloadDigest: String

    init(
        keyFingerprint: String,
        ownerCode: Int16,
        scopeData: Data,
        generationsData: Data,
        recordRevision: UInt64,
        recordTypeCode: Int16,
        codecVersion: Int64,
        operationData: Data,
        payload: Data
    ) {
        self.keyFingerprint = keyFingerprint
        self.ownerCode = ownerCode
        scopeDigest = Self.digest(scopeData)
        generationsDigest = Self.digest(generationsData)
        self.recordRevision = recordRevision
        self.recordTypeCode = recordTypeCode
        self.codecVersion = codecVersion
        operationDigest = Self.digest(operationData)
        payloadDigest = Self.digest(payload)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum PrivateOwnerRecordFreshness: Equatable, Sendable {
    case notProcessBound
    case currentProcess
    case requiresRevalidation
}

struct PrivateOwnerRecordRead: Sendable {
    let historicalRecord: OwnerStoreRecord
    let freshness: PrivateOwnerRecordFreshness
    let recordRevision: UInt64
    var quarantined = false

    func valueForCurrentWork() throws -> OwnerStoreRecord {
        // Preserve the historical row and bindings without granting current authority.
        guard !quarantined else { throw PrivateStoreFailure.make(.unavailable) }
        guard freshness != .requiresRevalidation else {
            throw PrivateStoreFailure.make(.staleGeneration)
        }
        return historicalRecord
    }
}

private extension OwnerStoreRecord {
    var requiresOwnerRevalidationAfterRestart: Bool {
        switch self {
        case .session, .operation, .notificationProjection:
            true
        default:
            false
        }
    }
}

/// Deterministic synchronization for initialization race tests; absent in production instances.
actor PrivateStoreOpenBarrier {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pauseIfRequested() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private enum PrivateStoreMetadataStatus {
    case initialized
    case compatible(UInt64)
    case unsupported(UInt32)
    case migrationRequired(UInt32)
    case corrupt
}

private enum PrivateStoreSaveOutcome: Sendable {
    case committed
    case reconciledAfterCommit
    case unknownBeforeCommit
    case unknownAfterCommit
    case stale
    case duplicateBatchIdentity
    case cancelled
    case saveFailed
    case failedBeforeSave(Failure)
}

private enum PrivateStoreFailure {
    static func make(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil,
        certainty: EffectCertainty = .unavailable,
        phase: FailurePhase = .committing
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : .persistence,
                code: code,
                phase: phase,
                retry: code == .unknownOutcome ? .afterReconciliation : .never,
                effectCertainty: certainty,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }
}

private struct PrivateEncodedMutation: Sendable {
    enum Action: Sendable {
        case upsert(PrivateEncodedOwnerRecord)
        case remove(expectedRecordRevision: UInt64)
    }

    let keyFingerprint: String
    let ownerCode: Int16
    let key: StoreRecordKey
    let action: Action
}

private struct PrivateEncodedOwnerRecord: Sendable {
    let ownerCode: Int16
    let recordTypeCode: Int16
    let version: Int64
    let data: Data
}

private struct PrivateEncodedBatch: Sendable {
    let mutations: [PrivateEncodedMutation]
    let totalBytes: Int
}

private struct PrivateCommitMutationIdentity: Codable, Sendable {
    let keyFingerprint: String
    let ownerCode: Int16
    let action: String
    let recordTypeCode: Int16?
    let codecVersion: Int64?
    let payloadDigest: String?
    let expectedRecordRevision: UInt64?
}

private struct PrivateCommitDigestMaterial: Codable, Sendable {
    let schemaID: UUID
    let schemaVersion: UInt32
    let batchID: UUID
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let expectedRevision: UInt64
    let mutations: [PrivateCommitMutationIdentity]
    let transferEvidence: PrivateTransferCommitEvidence?
    let providerFiles: [PrivateFileReferenceIdentity]?
}

/// Stable authorization and confirmed-effect identity for a transfer replay. This material is
/// hashed into the commit ledger and is never persisted in plaintext. It intentionally excludes
/// deadlines and observation times so a genuine exact retry can reconcile after those expire.
private struct PrivateTransferCommitEvidence: Codable, Sendable {
    let protectedInputID: UUID
    let protectedInputOperation: OperationIdentity
    let protectedInputScope: Scope
    let protectedInputGenerations: ContextGenerations
    let pendingInputDigest: ByStoreDomain.SHA256Digest?
    let pendingInputRevision: UInt64?
    let accountApproval: PrivateAccountApprovalIdentity
    let providerApproval: PrivateProviderApprovalIdentity
    let identityApproval: PrivateIdentityApprovalIdentity
    let requiredVaultReferences: [SecretRef]
    let vaultReceipts: [PrivateVaultReceiptIdentity]
    let requiredFileReferences: [PrivateFileReferenceIdentity]
    let fileReceipts: [PrivateFileReceiptIdentity]
}

private struct PrivateAccountApprovalIdentity: Codable, Sendable {
    let id: UUID
    let candidateID: UUID
    let candidateRevision: UInt64
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let expectedAccountRevision: UInt64?
    let stagedMaterial: SecretRef
}

private struct PrivateProviderApprovalIdentity: Codable, Sendable {
    let id: UUID
    let approvalID: UUID
    let candidateID: UUID
    let candidateRevision: UInt64
    let operation: OperationIdentity
    let sourceStateID: UUID
    let sourceScope: ProviderScope
    let sourceRevision: UInt64
    let sourceGenerations: ContextGenerations
    let sourceProvisioningStatus: ADIProvisioningStatus
    let sourceADIIdentifierReference: SecretRef?
    let sourceADIBlobReference: SecretRef?
    let sourceLibraryManifestDigest: Data?
    let destinationScope: ProviderScope
    let expectedDestinationRevision: UInt64?
    let destinationStateID: UUID
    let destinationRevision: UInt64
}

private struct PrivateIdentityApprovalIdentity: Codable, Sendable {
    let id: UUID
    let candidateID: UUID
    let candidateRevision: UInt64
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let expectedIdentityRevision: UInt64?
    let keyOwner: KeyOwnerScope
    let stagedKey: SecretRef
    let stagedCertificateMaterial: SecretRef?
}

private struct PrivateVaultReceiptIdentity: Codable, Sendable {
    let operation: OperationIdentity
    let owner: ProtectedValueOwner
    let scope: Scope
    let generations: ContextGenerations
    let outcome: String
    let reference: SecretRef?
    let failure: Failure?

    var stableSortKey: String {
        "\(owner.rawValue):\(reference?.id.uuidString ?? ""):\(outcome)"
    }
}

private struct PrivateFileReferenceIdentity: Codable, Sendable {
    let id: UUID
    let rootID: UUID
    let owner: ProtectedValueOwner
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let digest: Data
    let byteCount: UInt64
    let revision: UInt64

    init(_ reference: ProtectedFileReference) {
        id = reference.id
        rootID = reference.rootID
        owner = reference.owner
        operation = reference.operation
        scope = reference.scope
        generations = reference.generations
        digest = reference.digest.bytes
        byteCount = reference.byteCount
        revision = reference.revision
    }

    var stableSortKey: String { "\(rootID.uuidString):\(id.uuidString)" }
}

private struct PrivateFileReceiptIdentity: Codable, Sendable {
    let operation: OperationIdentity
    let rootID: UUID
    let owner: ProtectedValueOwner
    let scope: Scope
    let generations: ContextGenerations
    let outcome: String
    let reference: PrivateFileReferenceIdentity?
    let failure: Failure?

    var stableSortKey: String {
        "\(rootID.uuidString):\(reference?.id.uuidString ?? ""):\(outcome)"
    }
}

private struct PrivateCommitIdentity: Sendable {
    let batchID: UUID
    let operation: OperationIdentity
    let expectedRevision: UInt64
    let resultingRevision: UInt64
    let mutationDigest: String
}

private struct PrivateCommitLedger: Codable, Sendable {
    let batchID: UUID
    let operation: OperationIdentity
    let expectedRevision: UInt64
    let resultingRevision: UInt64
    let mutationDigest: String
}

private enum PrivateCommitIdentityBuilder {
    static func make(
        batch: OwnerMutationBatch,
        expectedRevision: StoreRevision,
        schema: StoreSchema,
        encodedBatch: PrivateEncodedBatch,
        providerFiles: [ProtectedFileReference] = []
    ) throws -> PrivateCommitIdentity {
        let mutations = encodedBatch.mutations.map { mutation -> PrivateCommitMutationIdentity in
            switch mutation.action {
            case .upsert(let payload):
                let digest = SHA256.hash(data: payload.data).map { String(format: "%02x", $0) }.joined()
                return PrivateCommitMutationIdentity(
                    keyFingerprint: mutation.keyFingerprint,
                    ownerCode: mutation.ownerCode,
                    action: "upsert",
                    recordTypeCode: payload.recordTypeCode,
                    codecVersion: payload.version,
                    payloadDigest: digest,
                    expectedRecordRevision: nil
                )
            case .remove(let expectedRecordRevision):
                return PrivateCommitMutationIdentity(
                    keyFingerprint: mutation.keyFingerprint,
                    ownerCode: mutation.ownerCode,
                    action: "remove",
                    recordTypeCode: nil,
                    codecVersion: nil,
                    payloadDigest: nil,
                    expectedRecordRevision: expectedRecordRevision
                )
            }
        }.sorted { $0.keyFingerprint < $1.keyFingerprint }
        let material = PrivateCommitDigestMaterial(
            schemaID: schema.id.rawValue,
            schemaVersion: schema.version,
            batchID: batch.batchID,
            operation: batch.operation,
            scope: batch.scope,
            generations: batch.generations,
            expectedRevision: expectedRevision.value,
            mutations: mutations,
            transferEvidence: try transferEvidence(for: batch),
            providerFiles: providerFiles.isEmpty ? nil : providerFiles.sorted {
                $0.id.uuidString < $1.id.uuidString
            }.map(PrivateFileReferenceIdentity.init)
        )
        let bytes = try PrivatePersistenceKey.encode(material)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return PrivateCommitIdentity(
            batchID: batch.batchID,
            operation: batch.operation,
            expectedRevision: expectedRevision.value,
            resultingRevision: try expectedRevision.successor().value,
            mutationDigest: digest
        )
    }

    private static func transferEvidence(
        for batch: OwnerMutationBatch
    ) throws -> PrivateTransferCommitEvidence? {
        guard case .transfer(let promotion) = batch else { return nil }

        let account = promotion.account
        let provider = promotion.provider
        let identity = promotion.identity
        let vaultReceipts = promotion.requiredVaultReceipts.map { receipt -> PrivateVaultReceiptIdentity in
            let outcome: String
            let reference: SecretRef?
            let failure: Failure?
            switch receipt.outcome {
            case .stored(let value): outcome = "stored"; reference = value; failure = nil
            case .borrowed: outcome = "borrowed"; reference = nil; failure = nil
            case .released(let value): outcome = "released"; reference = value; failure = nil
            case .removed(let value): outcome = "removed"; reference = value; failure = nil
            case .exported: outcome = "exported"; reference = nil; failure = nil
            case .transferInputConsumed: outcome = "transferInputConsumed"; reference = nil; failure = nil
            case .partial(let value): outcome = "partial"; reference = nil; failure = value
            case .unknown(let value): outcome = "unknown"; reference = nil; failure = value
            }
            return PrivateVaultReceiptIdentity(
                operation: receipt.operation,
                owner: receipt.owner,
                scope: receipt.scope,
                generations: receipt.generations,
                outcome: outcome,
                reference: reference,
                failure: failure
            )
        }.sorted { $0.stableSortKey < $1.stableSortKey }

        let fileReceipts = promotion.requiredFileReceipts.map { receipt -> PrivateFileReceiptIdentity in
            let outcome: String
            let reference: PrivateFileReferenceIdentity?
            let failure: Failure?
            switch receipt.outcome {
            case .staged(let value): outcome = "staged"; reference = PrivateFileReferenceIdentity(value); failure = nil
            case .promoted(let value): outcome = "promoted"; reference = PrivateFileReferenceIdentity(value); failure = nil
            case .readLease: outcome = "readLease"; reference = nil; failure = nil
            case .removed(let value): outcome = "removed"; reference = PrivateFileReferenceIdentity(value); failure = nil
            case .cleaned(let value): outcome = "cleaned"; reference = PrivateFileReferenceIdentity(value); failure = nil
            case .partial(let value): outcome = "partial"; reference = nil; failure = value
            case .unknown(let value): outcome = "unknown"; reference = nil; failure = value
            }
            return PrivateFileReceiptIdentity(
                operation: receipt.operation,
                rootID: receipt.rootID,
                owner: receipt.owner,
                scope: receipt.scope,
                generations: receipt.generations,
                outcome: outcome,
                reference: reference,
                failure: failure
            )
        }.sorted { $0.stableSortKey < $1.stableSortKey }

        return PrivateTransferCommitEvidence(
            protectedInputID: promotion.source.transferID,
            protectedInputOperation: promotion.source.operation,
            protectedInputScope: promotion.source.scope,
            protectedInputGenerations: promotion.source.generations,
            pendingInputDigest: promotion.source.pendingReference?.digest,
            pendingInputRevision: promotion.source.pendingReference?.revision,
            accountApproval: PrivateAccountApprovalIdentity(
                id: account.id,
                candidateID: account.candidateID.rawValue,
                candidateRevision: account.candidateRevision.rawValue,
                operation: account.operation,
                scope: account.scope.scope,
                generations: account.scope.generations,
                expectedAccountRevision: account.expectedAccountRevision?.rawValue,
                stagedMaterial: account.stagedMaterial
            ),
            providerApproval: PrivateProviderApprovalIdentity(
                id: provider.id,
                approvalID: provider.approvalID.rawValue,
                candidateID: provider.candidateID,
                candidateRevision: provider.candidateRevision.rawValue,
                operation: provider.operation,
                sourceStateID: provider.source.stateID.rawValue,
                sourceScope: provider.source.scope,
                sourceRevision: provider.source.revision.rawValue,
                sourceGenerations: provider.source.protectedGenerations,
                sourceProvisioningStatus: provider.source.provisioningStatus,
                sourceADIIdentifierReference: provider.source.adiIdentifierReference,
                sourceADIBlobReference: provider.source.adiBlobReference,
                sourceLibraryManifestDigest: provider.source.libraryManifestDigest?.bytes,
                destinationScope: provider.destinationScope,
                expectedDestinationRevision: provider.expectedDestinationRevision?.rawValue,
                destinationStateID: provider.destinationState.stateID.rawValue,
                destinationRevision: provider.destinationState.revision.rawValue
            ),
            identityApproval: PrivateIdentityApprovalIdentity(
                id: identity.id,
                candidateID: identity.candidateID,
                candidateRevision: identity.candidateRevision.rawValue,
                operation: identity.operation,
                scope: identity.scope,
                generations: identity.generations,
                expectedIdentityRevision: identity.expectedIdentityRevision?.rawValue,
                keyOwner: identity.keyOwner,
                stagedKey: identity.stagedKey,
                stagedCertificateMaterial: identity.stagedCertificateMaterial
            ),
            requiredVaultReferences: promotion.requiredVaultReceipts.compactMap(\.storedReference)
                .sorted { $0.id.uuidString < $1.id.uuidString },
            vaultReceipts: vaultReceipts,
            requiredFileReferences: promotion.requiredFileReferences.map(PrivateFileReferenceIdentity.init)
                .sorted { $0.stableSortKey < $1.stableSortKey },
            fileReceipts: fileReceipts
        )
    }
}

private enum PrivateOwnerMutationCodec {
    static func encode(_ batch: OwnerMutationBatch, configurationDigest: String? = nil) throws -> PrivateEncodedBatch {
        let mutations: [OwnerStoreMutation]
        switch batch {
        case .ownerChanges(let plan):
            mutations = plan.mutations
        case .transfer(let promotion):
            let records: [OwnerStoreRecord] = [
                .account(promotion.account.account),
                .provider(promotion.provider.destinationState),
                .identityKeyBinding(try IdentityKeyBindingRecord(
                    identity: promotion.identity.destinationReport,
                    keyReference: promotion.identity.stagedKey,
                    certificateMaterialReference: promotion.identity.stagedCertificateMaterial
                ))
            ] + promotion.account.memberships.map(OwnerStoreRecord.teamMembership)
            guard Set(records.map(\.key)).count == records.count,
                  records.allSatisfy({ [.accounts, .anisette, .identities].contains($0.owner) }) else {
                throw PrivateStoreFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            for record in records {
                try record.validate(
                    owner: record.owner,
                    operation: batch.operation,
                    scope: batch.scope,
                    generations: batch.generations
                )
            }
            mutations = records.map(OwnerStoreMutation.upsert)
        }
        guard !mutations.isEmpty,
              mutations.count <= OwnerMutationPlan.maximumMutations,
              Set(mutations.map(\.key)).count == mutations.count else {
            throw PrivateStoreFailure.make(.invalidInput, operation: batch.operation, scope: batch.scope)
        }
        var totalBytes = 0
        var result: [PrivateEncodedMutation] = []
        result.reserveCapacity(mutations.count)
        for mutation in mutations {
            let fingerprint: String
            if configurationDigest != nil, case .upsert(.configuration(let snapshot)) = mutation {
                fingerprint = try PrivatePersistenceKey.configurationSnapshot(id: snapshot.id, scope: snapshot.scope)
            } else {
                fingerprint = try PrivatePersistenceKey.record(mutation.key)
            }
            switch mutation {
            case .upsert(let record):
                let payload = try PrivateOwnerRecordCodec.encode(record, configurationDigest: configurationDigest)
                totalBytes += payload.data.count
                guard payload.data.count <= PrivateStore.maximumEncodedRecordBytes else {
                    throw PrivateStoreFailure.make(.invalidInput, operation: batch.operation, scope: batch.scope)
                }
                result.append(PrivateEncodedMutation(
                    keyFingerprint: fingerprint,
                    ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                    key: record.key,
                    action: .upsert(payload)
                ))
            case .remove(let key, let expectedRecordRevision):
                result.append(PrivateEncodedMutation(
                    keyFingerprint: fingerprint,
                    ownerCode: PrivatePersistenceKey.ownerCode(key.owner),
                    key: key,
                    action: .remove(expectedRecordRevision: expectedRecordRevision)
                ))
            }
        }
        return PrivateEncodedBatch(mutations: result, totalBytes: totalBytes)
    }
}

/// Private, deterministic v1 payload codec. Unsupported record cases fail closed before a write.
private enum PrivateOwnerRecordCodec {
    private static let version: Int64 = 1
    private static let formatIdentifier = "com.bystore.persistence.owner-record"
    private static let configurationRecordCode: Int16 = 1
    private static let configurationRetentionRecordCode: Int16 = 19
    private static let providerRegistryRecordCode: Int16 = 20
    private static let accountRecordCode: Int16 = 2
    private static let teamMembershipRecordCode: Int16 = 3
    private static let sessionRecordCode: Int16 = 4
    private static let providerRecordCode: Int16 = 5
    private static let identityRecordCode: Int16 = 6
    private static let profileSetRecordCode: Int16 = 7
    private static let portalSnapshotRecordCode: Int16 = 8
    private static let deviceRecordCode: Int16 = 9
    private static let pairingRecordCode: Int16 = 10
    private static let installedApplicationRecordCode: Int16 = 11
    private static let catalogApplicationRecordCode: Int16 = 12
    private static let artifactRecordCode: Int16 = 13
    private static let signingArtifactRecordCode: Int16 = 14
    private static let backupRecordCode: Int16 = 15
    private static let operationRecordCode: Int16 = 16
    private static let notificationProjectionRecordCode: Int16 = 17
    private static let widgetProjectionRecordCode: Int16 = 18
    private static let m17DatabaseMaintenanceRecordCode: Int16 = 21
    static let identityKeyBindingRecordCode: Int16 = 22
    static let identityLifecycleRecordCode: Int16 = 23
    private static let portalAppIDRecordCode: Int16 = 24

    static func isConfigurationSnapshot(_ typeCode: Int16) -> Bool {
        typeCode == configurationRecordCode
    }

    static var configurationSnapshotTypeCode: Int16 { configurationRecordCode }
    static var configurationRetentionTypeCode: Int16 { configurationRetentionRecordCode }
    static var providerRegistryTypeCode: Int16 { providerRegistryRecordCode }
    static var m17DatabaseMaintenanceTypeCode: Int16 { m17DatabaseMaintenanceRecordCode }
    static var identityRecordTypeCode: Int16 { identityRecordCode }
    static var identityKeyBindingTypeCode: Int16 { identityKeyBindingRecordCode }
    static var identityLifecycleTypeCode: Int16 { identityLifecycleRecordCode }
    static var portalAppIDTypeCode: Int16 { portalAppIDRecordCode }

    static func validateRecordRevision(
        _ record: OwnerStoreRecord,
        recordRevision: UInt64,
        scope: Scope
    ) throws {
        switch record {
        case .m17DatabaseMaintenance(let state):
            guard state.ownerRevision.rawValue == recordRevision else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: scope)
            }
        case .identityLifecycle(let lifecycle):
            guard lifecycle.transitionSequence == recordRevision else {
                throw PrivateStoreFailure.make(.integrityFailure, operation: lifecycle.operation, scope: scope)
            }
        default:
            return
        }
    }

    static func validateEncodedRecordRevision(
        _ encoded: PrivateEncodedOwnerRecord,
        recordRevision: UInt64,
        scope: Scope
    ) throws {
        guard encoded.recordTypeCode == m17DatabaseMaintenanceRecordCode else { return }
        let record = try decode(typeCode: encoded.recordTypeCode, version: encoded.version, payload: encoded.data)
        try validateRecordRevision(record, recordRevision: recordRevision, scope: scope)
    }

    static func encodeProviderRegistry(
        snapshotID: ConfigSnapshotID,
        registry: ProviderRegistrySnapshot
    ) throws -> PrivateEncodedOwnerRecord {
        guard snapshotID.scope.accountID == nil, snapshotID.scope.teamID == nil,
              snapshotID.scope.deviceID == nil, snapshotID.scope.appID == nil,
              snapshotID.scope.sourceID == nil,
              (try? ProviderRegistrySnapshot(entries: registry.entries)) == registry else {
            throw PrivateStoreFailure.make(.invalidInput, scope: snapshotID.scope)
        }
        let payload = PrivateProviderRegistryPayload(snapshotID: snapshotID, registry: registry)
        return try encoded(
            ownerCode: PrivatePersistenceKey.ownerCode(.configuration),
            recordTypeCode: providerRegistryRecordCode,
            payload: try PrivatePersistenceKey.encode(payload)
        )
    }

    static func providerRegistry(
        typeCode: Int16,
        version: Int64,
        payload: Data,
        snapshotID: ConfigSnapshotID
    ) throws -> ProviderRegistrySnapshot {
        guard typeCode == providerRegistryRecordCode,
              payload.count <= PrivateStore.maximumEncodedRecordBytes,
              version == Self.version else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
        }
        do {
            let envelope = try PrivatePersistenceKey.decode(PrivateOwnerRecordEnvelope.self, from: payload)
            guard envelope.formatIdentifier == formatIdentifier,
                  envelope.formatVersion == version,
                  envelope.recordTypeCode == typeCode else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
            }
            let stored = try PrivatePersistenceKey.decode(PrivateProviderRegistryPayload.self, from: envelope.payload)
            guard stored.schemaVersion == 1, stored.snapshotID == snapshotID else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
            }
            return try stored.value
        } catch {
            throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
        }
    }

    static func providerRegistrySnapshotID(typeCode: Int16, version: Int64, payload: Data) throws -> ConfigSnapshotID {
        guard typeCode == providerRegistryRecordCode,
              payload.count <= PrivateStore.maximumEncodedRecordBytes,
              version == Self.version else { throw PrivateStoreFailure.make(.integrityFailure) }
        do {
            let envelope = try PrivatePersistenceKey.decode(PrivateOwnerRecordEnvelope.self, from: payload)
            guard envelope.formatIdentifier == formatIdentifier,
                  envelope.formatVersion == version,
                  envelope.recordTypeCode == typeCode else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            let stored = try PrivatePersistenceKey.decode(PrivateProviderRegistryPayload.self, from: envelope.payload)
            guard stored.schemaVersion == 1 else { throw PrivateStoreFailure.make(.integrityFailure) }
            _ = try stored.value
            return stored.snapshotID
        } catch {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
    }

    static func encode(_ record: OwnerStoreRecord, configurationDigest: String? = nil) throws -> PrivateEncodedOwnerRecord {
        switch record {
        case .configuration(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: configurationRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateConfigSnapshotPayload(value, requestDigest: configurationDigest))
            )
        case .configurationRetention(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: configurationRetentionRecordCode,
                payload: try PrivatePersistenceKey.encode(value)
            )
        case .account(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: accountRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateAccountRecordPayload(value))
            )
        case .teamMembership(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: teamMembershipRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateTeamMembershipPayload(value))
            )
        case .session(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: sessionRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateAuthenticationSessionPayload(value))
            )
        case .provider(let value):
            let payload = PrivateProviderRecordPayload(
                stateID: value.stateID,
                scope: value.scope,
                revision: value.revision,
                provisioningStatus: value.provisioningStatus,
                adiIdentifierReference: value.adiIdentifierReference,
                adiBlobReference: value.adiBlobReference,
                libraryManifestDigest: value.libraryManifestDigest,
                protectedGenerations: value.protectedGenerations
            )
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: providerRecordCode,
                payload: try PrivatePersistenceKey.encode(payload)
            )
        case .identity(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: identityRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateIdentityReportPayload(value))
            )
        case .identityKeyBinding(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: identityKeyBindingRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateIdentityKeyBindingPayload(value))
            )
        case .identityLifecycle(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: identityLifecycleRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateIdentityLifecyclePayload(value))
            )
        case .profileSet(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: profileSetRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateProfileSetPayload(value))
            )
        case .portalAppID(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: portalAppIDRecordCode,
                payload: PrivatePersistenceKey.encode(PrivatePortalAppIDRecordPayload(value))
            )
        case .portalSnapshot(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: portalSnapshotRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivatePortalSnapshotPayload(value))
            )
        case .device(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: deviceRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateDeviceIdentityPayload(value))
            )
        case .pairing(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: pairingRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivatePairingRecordPayload(value))
            )
        case .installedApplication(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: installedApplicationRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateInstalledApplicationPayload(value))
            )
        case .catalogApplication(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: catalogApplicationRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateCatalogApplicationPayload(value))
            )
        case .artifact(let value):
            let payload = PrivateArtifactRecordPayload(
                id: value.id,
                byteCount: value.byteCount,
                manifestID: value.manifestID,
                storageReferenceID: value.storageReferenceID
            )
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: artifactRecordCode,
                payload: try PrivatePersistenceKey.encode(payload)
            )
        case .signingArtifact(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: signingArtifactRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateSigningArtifactPayload(value))
            )
        case .backup(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: backupRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateBackupManifestPayload(value))
            )
        case .operation(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: operationRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateOperationSnapshotPayload(value))
            )
        case .notificationProjection(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: notificationProjectionRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateNotificationProjectionPayload(value))
            )
        case .widgetProjection(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: widgetProjectionRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateWidgetProjectionPayload(value))
            )
        case .m17DatabaseMaintenance(let value):
            return try encoded(
                ownerCode: PrivatePersistenceKey.ownerCode(record.owner),
                recordTypeCode: m17DatabaseMaintenanceRecordCode,
                payload: try PrivatePersistenceKey.encode(PrivateM17DatabaseMaintenancePayload(value))
            )
        }
    }

    static func configurationSnapshot(typeCode: Int16, version: Int64, payload: Data) throws -> PrivateConfigSnapshotPayload {
        guard isConfigurationSnapshot(typeCode),
              payload.count <= PrivateStore.maximumEncodedRecordBytes,
              version == Self.version else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        do {
            let envelope = try PrivatePersistenceKey.decode(PrivateOwnerRecordEnvelope.self, from: payload)
            guard envelope.formatIdentifier == formatIdentifier,
                  envelope.formatVersion == version,
                  envelope.recordTypeCode == typeCode else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return try PrivatePersistenceKey.decode(PrivateConfigSnapshotPayload.self, from: envelope.payload)
        } catch {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
    }

    static func decode(typeCode: Int16, version: Int64, payload: Data) throws -> OwnerStoreRecord {
        guard payload.count <= PrivateStore.maximumEncodedRecordBytes else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        guard version == Self.version else {
            throw PrivateStoreFailure.make(.unavailable)
        }
        do {
            let envelope = try PrivatePersistenceKey.decode(PrivateOwnerRecordEnvelope.self, from: payload)
            guard envelope.formatIdentifier == formatIdentifier,
                  envelope.formatVersion == version,
                  envelope.recordTypeCode == typeCode else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            if typeCode == configurationRecordCode {
                return .configuration(try PrivatePersistenceKey.decode(PrivateConfigSnapshotPayload.self, from: envelope.payload).value)
            }
            if typeCode == configurationRetentionRecordCode {
                return .configurationRetention(try PrivatePersistenceKey.decode(ConfigurationRetainedReference.self, from: envelope.payload))
            }
            if typeCode == accountRecordCode {
                return .account(try PrivatePersistenceKey.decode(PrivateAccountRecordPayload.self, from: envelope.payload).value)
            }
            if typeCode == teamMembershipRecordCode {
                return .teamMembership(try PrivatePersistenceKey.decode(PrivateTeamMembershipPayload.self, from: envelope.payload).value)
            }
            if typeCode == sessionRecordCode {
                return .session(try PrivatePersistenceKey.decode(PrivateAuthenticationSessionPayload.self, from: envelope.payload).value)
            }
            if typeCode == providerRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateProviderRecordPayload.self, from: envelope.payload)
                return .provider(try ProviderStateSnapshot(
                    stateID: value.stateID,
                    scope: value.scope,
                    revision: value.revision,
                    provisioningStatus: value.provisioningStatus,
                    adiIdentifierReference: value.adiIdentifierReference,
                    adiBlobReference: value.adiBlobReference,
                    libraryManifestDigest: value.libraryManifestDigest,
                    protectedGenerations: value.protectedGenerations
                ))
            }
            if typeCode == identityRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateIdentityReportPayload.self, from: envelope.payload)
                return .identity(try value.reconstruct())
            }
            if typeCode == identityKeyBindingRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateIdentityKeyBindingPayload.self, from: envelope.payload)
                return .identityKeyBinding(try value.reconstruct())
            }
            if typeCode == identityLifecycleRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateIdentityLifecyclePayload.self, from: envelope.payload)
                return .identityLifecycle(try value.reconstruct())
            }
            if typeCode == profileSetRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateProfileSetPayload.self, from: envelope.payload)
                return .profileSet(try value.reconstruct())
            }
            if typeCode == portalAppIDRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivatePortalAppIDRecordPayload.self, from: envelope.payload)
                return .portalAppID(try value.reconstruct())
            }
            if typeCode == portalSnapshotRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivatePortalSnapshotPayload.self, from: envelope.payload)
                return .portalSnapshot(try value.reconstruct())
            }
            if typeCode == deviceRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateDeviceIdentityPayload.self, from: envelope.payload)
                return .device(try value.reconstruct())
            }
            if typeCode == pairingRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivatePairingRecordPayload.self, from: envelope.payload)
                return .pairing(try value.reconstruct())
            }
            if typeCode == installedApplicationRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateInstalledApplicationPayload.self, from: envelope.payload)
                return .installedApplication(try value.reconstruct())
            }
            if typeCode == catalogApplicationRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateCatalogApplicationPayload.self, from: envelope.payload)
                return .catalogApplication(try value.reconstruct())
            }
            if typeCode == notificationProjectionRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateNotificationProjectionPayload.self, from: envelope.payload)
                return .notificationProjection(try value.reconstruct())
            }
            if typeCode == widgetProjectionRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateWidgetProjectionPayload.self, from: envelope.payload)
                return .widgetProjection(try value.reconstruct())
            }
            if typeCode == m17DatabaseMaintenanceRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateM17DatabaseMaintenancePayload.self, from: envelope.payload)
                return .m17DatabaseMaintenance(try value.reconstruct())
            }
            if typeCode == artifactRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateArtifactRecordPayload.self, from: envelope.payload)
                return .artifact(try value.reconstruct())
            }
            if typeCode == signingArtifactRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateSigningArtifactPayload.self, from: envelope.payload)
                return .signingArtifact(try value.reconstruct())
            }
            if typeCode == backupRecordCode {
                let value = try PrivatePersistenceKey.decode(PrivateBackupManifestPayload.self, from: envelope.payload)
                return .backup(try value.reconstruct())
            }
            guard typeCode == operationRecordCode else { throw PrivateStoreFailure.make(.unavailable) }
            let value = try PrivatePersistenceKey.decode(PrivateOperationSnapshotPayload.self, from: envelope.payload)
            return .operation(try value.reconstruct())
        } catch let failure as Failure {
            throw failure
        } catch {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
    }

    private static func encoded(
        ownerCode: Int16,
        recordTypeCode: Int16,
        payload: Data
    ) throws -> PrivateEncodedOwnerRecord {
        let envelope = PrivateOwnerRecordEnvelope(
            formatIdentifier: formatIdentifier,
            formatVersion: version,
            recordTypeCode: recordTypeCode,
            payload: payload
        )
        return PrivateEncodedOwnerRecord(
            ownerCode: ownerCode,
            recordTypeCode: recordTypeCode,
            version: version,
            data: try PrivatePersistenceKey.encode(envelope)
        )
    }
}

private struct PrivateProvisioningEntitlementPayload: Codable, Sendable {
    let key: String
    let kind: String
    let string: String?
    let boolean: Bool?
    let integer: Int64?
    let strings: [String]?
    private enum Keys: String, CaseIterable { case key, kind, string, boolean, integer, strings }

    init(_ value: ProvisioningEntitlement) {
        key = value.key
        switch value.value {
        case .string(let value): kind = "string"; string = value; boolean = nil; integer = nil; strings = nil
        case .boolean(let value): kind = "boolean"; string = nil; boolean = value; integer = nil; strings = nil
        case .integer(let value): kind = "integer"; string = nil; boolean = nil; integer = value; strings = nil
        case .strings(let value): kind = "strings"; string = nil; boolean = nil; integer = nil; strings = value
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: ["key", "kind"],
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        key = try container.decode(String.self, forKey: PrivateStoreCodingKey("key"))
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        string = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("string"))
        boolean = try container.decodeIfPresent(Bool.self, forKey: PrivateStoreCodingKey("boolean"))
        integer = try container.decodeIfPresent(Int64.self, forKey: PrivateStoreCodingKey("integer"))
        strings = try container.decodeIfPresent([String].self, forKey: PrivateStoreCodingKey("strings"))
    }

    func reconstruct() throws -> ProvisioningEntitlement {
        let value: ProvisioningEntitlementValue
        switch kind {
        case "string" where string != nil && boolean == nil && integer == nil && strings == nil:
            value = .string(try requireDecodedString(string))
        case "boolean" where string == nil && boolean != nil && integer == nil && strings == nil:
            value = .boolean(boolean!)
        case "integer" where string == nil && boolean == nil && integer != nil && strings == nil:
            value = .integer(integer!)
        case "strings" where string == nil && boolean == nil && integer == nil && strings != nil:
            value = .strings(strings!)
        default:
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try ProvisioningEntitlement(key: key, value: value)
    }
}

private func requireDecodedString(_ value: String?) throws -> String {
    guard let value else { throw PrivateStoreFailure.make(.integrityFailure) }
    return value
}

private struct PrivateProvisioningProfilePayload: Codable, Sendable {
    let profileID: ProfileID
    let profileUUID: UUID
    let accountTeam: AccountTeamKey
    let bundlePatternKind: String
    let bundleIdentifier: String
    let createdAt: Date
    let expiresAt: Date
    let certificateIDs: [CertificateID]
    let deviceIdentifiers: [String]
    let appGroups: [PrivateProvisioningGroupPayload]
    let capabilities: [String]
    let entitlements: [PrivateProvisioningEntitlementPayload]
    let signatureTrust: String
    let trustEvidence: PrivateProfileTrustPayload?
    let externalRevision: String?
    private enum Keys: String, CaseIterable {
        case profileID, profileUUID, accountTeam, bundlePatternKind, bundleIdentifier, createdAt, expiresAt
        case certificateIDs, deviceIdentifiers, appGroups, capabilities, entitlements, signatureTrust
        case trustEvidence, externalRevision
    }

    init(_ value: ProvisioningProfile) {
        profileID = value.profileID
        profileUUID = value.profileUUID
        accountTeam = value.accountTeam
        switch value.bundlePattern {
        case .exact(let identifier): bundlePatternKind = "exact"; bundleIdentifier = identifier.rawValue
        case .descendants(let identifier): bundlePatternKind = "descendants"; bundleIdentifier = identifier.rawValue
        }
        createdAt = value.createdAt
        expiresAt = value.expiresAt
        certificateIDs = value.certificateIDs
        deviceIdentifiers = value.deviceIdentifiers.map(\.rawValue)
        appGroups = value.appGroups.map(PrivateProvisioningGroupPayload.init)
        capabilities = value.capabilities.map(\.rawValue)
        entitlements = value.entitlements.entries.map(PrivateProvisioningEntitlementPayload.init)
        signatureTrust = value.signatureTrust.rawValue
        trustEvidence = value.trustEvidence.map(PrivateProfileTrustPayload.init)
        externalRevision = value.externalRevision?.rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting(["trustEvidence", "externalRevision"]),
            allowed: Set(Keys.allCases.map(\.rawValue)), decoder: decoder
        )
        profileID = try container.decode(ProfileID.self, forKey: PrivateStoreCodingKey("profileID"))
        profileUUID = try container.decode(UUID.self, forKey: PrivateStoreCodingKey("profileUUID"))
        accountTeam = try container.decode(AccountTeamKey.self, forKey: PrivateStoreCodingKey("accountTeam"))
        bundlePatternKind = try container.decode(String.self, forKey: PrivateStoreCodingKey("bundlePatternKind"))
        bundleIdentifier = try container.decode(String.self, forKey: PrivateStoreCodingKey("bundleIdentifier"))
        createdAt = try container.decode(Date.self, forKey: PrivateStoreCodingKey("createdAt"))
        expiresAt = try container.decode(Date.self, forKey: PrivateStoreCodingKey("expiresAt"))
        certificateIDs = try container.decode([CertificateID].self, forKey: PrivateStoreCodingKey("certificateIDs"))
        deviceIdentifiers = try container.decode([String].self, forKey: PrivateStoreCodingKey("deviceIdentifiers"))
        appGroups = try container.decode([PrivateProvisioningGroupPayload].self, forKey: PrivateStoreCodingKey("appGroups"))
        capabilities = try container.decode([String].self, forKey: PrivateStoreCodingKey("capabilities"))
        entitlements = try container.decode([PrivateProvisioningEntitlementPayload].self, forKey: PrivateStoreCodingKey("entitlements"))
        signatureTrust = try container.decode(String.self, forKey: PrivateStoreCodingKey("signatureTrust"))
        trustEvidence = try container.decodeIfPresent(PrivateProfileTrustPayload.self, forKey: PrivateStoreCodingKey("trustEvidence"))
        externalRevision = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("externalRevision"))
    }

    func reconstruct() throws -> ProvisioningProfile {
        let pattern: ProfileBundlePattern
        switch bundlePatternKind {
        case "exact": pattern = .exact(EffectiveBundleID(rawValue: bundleIdentifier))
        case "descendants": pattern = .descendants(of: EffectiveBundleID(rawValue: bundleIdentifier))
        default: throw PrivateStoreFailure.make(.integrityFailure)
        }
        guard let trust = ProfileSignatureTrust(rawValue: signatureTrust) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try ProvisioningProfile(
            profileID: profileID, profileUUID: profileUUID, accountTeam: accountTeam,
            bundlePattern: pattern, createdAt: createdAt, expiresAt: expiresAt,
            certificateIDs: certificateIDs,
            deviceIdentifiers: try deviceIdentifiers.map(PortalDeviceIdentifier.init(rawValue:)),
            appGroups: try appGroups.map { try $0.reconstruct() },
            capabilities: try capabilities.map(PortalCapabilityIdentifier.init(rawValue:)),
            entitlements: ProvisioningEntitlements(entries: try entitlements.map { try $0.reconstruct() }),
            signatureTrust: trust,
            trustEvidence: try trustEvidence?.reconstruct(),
            externalRevision: try externalRevision.map(PortalResourceRevision.init(rawValue:))
        )
    }
}

private struct PrivateProvisioningGroupPayload: Codable, Sendable {
    let accountTeam: AccountTeamKey
    let identifier: String
    init(_ value: ProvisioningGroupAuthorization) { accountTeam = value.accountTeam; identifier = value.identifier.rawValue }
    func reconstruct() throws -> ProvisioningGroupAuthorization {
        try ProvisioningGroupAuthorization(accountTeam: accountTeam, identifier: PortalGroupIdentifier(rawValue: identifier))
    }
}

private struct PrivateProfileTrustPayload: Codable, Sendable {
    let profileID: ProfileID
    let evidenceLevel: EvidenceLevel
    let verifiedAt: Date
    init(_ value: ProfileTrustEvidence) { profileID = value.profileID; evidenceLevel = value.evidenceLevel; verifiedAt = value.verifiedAt }
    func reconstruct() throws -> ProfileTrustEvidence {
        try ProfileTrustEvidence(profileID: profileID, evidenceLevel: evidenceLevel, verifiedAt: verifiedAt)
    }
}

private struct PrivateProfileAssignmentPayload: Codable, Sendable {
    let targetPath: String
    let profile: PrivateProvisioningProfilePayload
    init(_ value: BundleProfileAssignment) {
        targetPath = value.targetPath.rawValue
        profile = PrivateProvisioningProfilePayload(value.profile)
    }
    func reconstruct() throws -> BundleProfileAssignment {
        BundleProfileAssignment(targetPath: try BundleRelativePath(rawValue: targetPath), profile: try profile.reconstruct())
    }
}

private struct PrivateOperationEffectIntentPayload: Codable, Sendable {
    let operationID: OperationID
    let effectID: EffectID
    let attemptID: AttemptID
    let planRevision: UInt64
    let planDigest: ByStoreDomain.SHA256Digest
    let kind: String
    let scope: Scope
    let generations: ContextGenerations
    let subjectIDs: [EvidenceSubjectID]
    let desiredDigest: ByStoreDomain.SHA256Digest?
    let priorDigest: ByStoreDomain.SHA256Digest?
    let deadlineUptimeNanoseconds: UInt64
    let requiresObservation: Bool
    init(_ value: OperationEffectIntent) {
        operationID = value.operationID; effectID = value.effectID; attemptID = value.attemptID
        planRevision = value.planVersion.revision; planDigest = value.planVersion.digest
        kind = value.kind.rawValue; scope = value.scope; generations = value.generations
        subjectIDs = value.subjectIDs; desiredDigest = value.desiredDigest; priorDigest = value.priorDigest
        deadlineUptimeNanoseconds = value.deadline.instant.uptimeNanoseconds
        requiresObservation = value.requiresObservation
    }
    func reconstruct() throws -> OperationEffectIntent {
        guard let kind = OperationEffectKind(rawValue: kind) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return OperationEffectIntent(
            operationID: operationID, effectID: effectID, attemptID: attemptID,
            planVersion: OperationPlanVersion(revision: planRevision, digest: planDigest), kind: kind,
            scope: scope, generations: generations, subjectIDs: subjectIDs,
            desiredDigest: desiredDigest, priorDigest: priorDigest,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptimeNanoseconds)),
            requiresObservation: requiresObservation
        )
    }
}

private struct PrivateSigningProfileBindingPayload: Codable, Sendable {
    let targetPath: String
    let profileID: ProfileID

    init(_ value: SigningProfileBinding) {
        targetPath = value.targetPath.rawValue
        profileID = value.profileID
    }

    func reconstruct() throws -> SigningProfileBinding {
        SigningProfileBinding(targetPath: try BundleRelativePath(rawValue: targetPath), profileID: profileID)
    }
}

private struct PrivateVerificationFindingPayload: Codable, Sendable {
    let dimension: String
    let status: String
    let evidence: RedactedEvidence?
    let failureCode: String?

    init(_ value: VerificationFinding) {
        dimension = value.dimension.rawValue
        status = value.status.rawValue
        evidence = value.evidence
        failureCode = value.failureCode?.rawValue
    }

    func reconstruct() throws -> VerificationFinding {
        guard let dimension = VerificationDimension(rawValue: dimension),
              let status = VerificationStatus(rawValue: status) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let reconstructedFailureCode: FailureCode?
        if let failureCode {
            guard let value = FailureCode(rawValue: failureCode) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            reconstructedFailureCode = value
        } else {
            reconstructedFailureCode = nil
        }
        return try VerificationFinding(
            dimension: dimension,
            status: status,
            evidence: evidence,
            failureCode: reconstructedFailureCode
        )
    }
}

private struct PrivateVerificationReportPayload: Codable, Sendable {
    let artifactID: ArtifactID
    let manifestID: ManifestID?
    let policyRevision: UInt64
    let requiredDimensions: [String]
    let findings: [PrivateVerificationFindingPayload]

    init(_ value: VerificationReport) {
        artifactID = value.artifactID
        manifestID = value.manifestID
        policyRevision = value.policyRevision
        requiredDimensions = value.requiredDimensions.map(\.rawValue).sorted()
        findings = value.findings.map(PrivateVerificationFindingPayload.init)
    }

    func reconstruct(for artifact: ArtifactRef) throws -> VerificationReport {
        guard artifactID == artifact.id,
              manifestID == artifact.manifestID,
              Set(requiredDimensions).count == requiredDimensions.count,
              requiredDimensions == requiredDimensions.sorted() else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let dimensions = try requiredDimensions.map { rawValue -> VerificationDimension in
            guard let value = VerificationDimension(rawValue: rawValue) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return value
        }
        let findings = try self.findings.map { try $0.reconstruct() }
        guard findings.map(\.dimension) == findings.map(\.dimension).sorted(by: { $0.rawValue < $1.rawValue }) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let policy = try VerificationPolicy(revision: policyRevision, requiredDimensions: Set(dimensions))
        return try VerificationReport(artifact: artifact, policy: policy, findings: findings)
    }
}

private struct PrivateSigningArtifactPayload: Codable, Sendable {
    let id: SigningArtifactID
    let artifact: PrivateArtifactRecordPayload
    let operation: OperationIdentity
    let parentArtifactID: ArtifactID
    let inputManifestID: ManifestID
    let certificateID: CertificateID
    let profileBindings: [PrivateSigningProfileBindingPayload]
    let signingPlanDigest: ArtifactPlanDigest
    let verificationReport: PrivateVerificationReportPayload?

    init(_ value: SigningArtifact) {
        id = value.id
        artifact = PrivateArtifactRecordPayload(
            id: value.artifact.id,
            byteCount: value.artifact.byteCount,
            manifestID: value.artifact.manifestID,
            storageReferenceID: value.artifact.storageReferenceID
        )
        operation = value.operation
        parentArtifactID = value.parentArtifactID
        inputManifestID = value.inputManifestID
        certificateID = value.certificateID
        profileBindings = value.profileBindings.map(PrivateSigningProfileBindingPayload.init)
        signingPlanDigest = value.signingPlanDigest
        verificationReport = value.verificationReport.map(PrivateVerificationReportPayload.init)
    }

    func reconstruct() throws -> SigningArtifact {
        let artifact = try artifact.reconstruct()
        return try SigningArtifact(
            restoring: id,
            artifact: artifact,
            operation: operation,
            parentArtifactID: parentArtifactID,
            inputManifestID: inputManifestID,
            certificateID: certificateID,
            profileBindings: try profileBindings.map { try $0.reconstruct() },
            signingPlanDigest: signingPlanDigest,
            verificationReport: try verificationReport?.reconstruct(for: artifact)
        )
    }
}

private struct PrivateBackupRootPayload: Codable, Sendable {
    let kind: String
    let appGroup: AccountTeamResourceKey?

    init(_ value: BackupDataRoot) {
        switch value {
        case .documents:
            kind = "documents"; appGroup = nil
        case .library:
            kind = "library"; appGroup = nil
        case .appGroup(let key):
            kind = "appGroup"; appGroup = key
        }
    }

    func reconstruct() throws -> BackupDataRoot {
        switch kind {
        case "documents" where appGroup == nil: .documents
        case "library" where appGroup == nil: .library
        case "appGroup" where appGroup != nil: .appGroup(appGroup!)
        default: throw PrivateStoreFailure.make(.integrityFailure)
        }
    }
}

private struct PrivateBackupEntryKindPayload: Codable, Sendable {
    let kind: String
    let symbolicLinkTarget: String?

    init(_ value: BackupManifestEntryKind) {
        switch value {
        case .file:
            kind = "file"; symbolicLinkTarget = nil
        case .directory:
            kind = "directory"; symbolicLinkTarget = nil
        case .symbolicLink(let target):
            kind = "symbolicLink"; symbolicLinkTarget = target.rawValue
        }
    }

    func reconstruct() throws -> BackupManifestEntryKind {
        switch kind {
        case "file" where symbolicLinkTarget == nil: .file
        case "directory" where symbolicLinkTarget == nil: .directory
        case "symbolicLink" where symbolicLinkTarget != nil:
            .symbolicLink(target: try BackupRelativePath(rawValue: symbolicLinkTarget!))
        default: throw PrivateStoreFailure.make(.integrityFailure)
        }
    }
}

private struct PrivateBackupContentPayload: Codable, Sendable {
    let id: UUID
    let byteCount: UInt64
    let digest: ByStoreDomain.SHA256Digest

    init?(_ value: BackupContentReference?) {
        guard let value else { return nil }
        id = value.id; byteCount = value.byteCount; digest = value.digest
    }

    func reconstruct() throws -> BackupContentReference {
        try BackupContentReference(id: id, byteCount: byteCount, digest: digest)
    }
}

private struct PrivateBackupManifestEntryPayload: Codable, Sendable {
    let root: PrivateBackupRootPayload
    let path: String
    let kind: PrivateBackupEntryKindPayload
    let byteCount: UInt64
    let digest: ByStoreDomain.SHA256Digest
    let mode: UInt16
    let content: PrivateBackupContentPayload?

    init(_ value: BackupManifestEntry) {
        root = PrivateBackupRootPayload(value.root)
        path = value.path.rawValue
        kind = PrivateBackupEntryKindPayload(value.kind)
        byteCount = value.byteCount
        digest = value.digest
        mode = value.mode
        content = PrivateBackupContentPayload(value.content)
    }

    func reconstruct() throws -> BackupManifestEntry {
        try BackupManifestEntry(
            root: root.reconstruct(),
            path: BackupRelativePath(rawValue: path),
            kind: kind.reconstruct(),
            byteCount: byteCount,
            digest: digest,
            mode: mode,
            content: try content?.reconstruct()
        )
    }
}

private struct PrivateBackupExclusionPayload: Codable, Sendable {
    let root: PrivateBackupRootPayload
    let path: String?
    let reason: String

    init(_ value: BackupExclusion) {
        root = PrivateBackupRootPayload(value.root)
        path = value.path?.rawValue
        reason = value.reason.rawValue
    }

    func reconstruct() throws -> BackupExclusion {
        guard let reason = BackupExclusionReason(rawValue: reason) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return BackupExclusion(
            root: try root.reconstruct(),
            path: try path.map(BackupRelativePath.init(rawValue:)),
            reason: reason
        )
    }
}

private struct PrivateBackupSkippedPayload: Codable, Sendable {
    let root: PrivateBackupRootPayload
    let path: String?
    let reason: String

    init(_ value: BackupSkippedEntry) {
        root = PrivateBackupRootPayload(value.root)
        path = value.path?.rawValue
        reason = value.reason.rawValue
    }

    func reconstruct() throws -> BackupSkippedEntry {
        guard let reason = BackupSkipReason(rawValue: reason) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return BackupSkippedEntry(
            root: try root.reconstruct(),
            path: try path.map(BackupRelativePath.init(rawValue:)),
            reason: reason
        )
    }
}

private struct PrivateBackupManifestPayload: Codable, Sendable {
    let id: BackupID
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let installedApplicationID: InstalledAppID
    let installedKey: InstalledApplicationKey
    let installedRevision: UInt64
    let originalBundleID: OriginalBundleID
    let effectiveBundleID: EffectiveBundleID
    let capturedVersion: String
    let capturedBuild: String?
    let sourceReleaseID: ReleaseID?
    let deviceID: DeviceID
    let accountID: AccountID?
    let teamID: AppleTeamID?
    let helperBundleID: EffectiveBundleID
    let helperVersion: String
    let helperArtifact: PrivateArtifactRecordPayload
    let helperNonce: UUID
    let transferRootID: UUID
    let capturedAt: Date
    let operatingSystemVersion: String
    let profileMappingRevision: UInt64
    let groupMappingRevision: UInt64
    let originalPayload: PrivateArtifactRecordPayload
    let originalSigner: PrivateInstalledSignerPayload?
    let appGroups: [AccountTeamResourceKey]
    let expectedRoots: [PrivateBackupRootPayload]
    let capturedRoots: [PrivateBackupRootPayload]
    let exclusions: [PrivateBackupExclusionPayload]
    let skippedEntries: [PrivateBackupSkippedPayload]
    let entries: [PrivateBackupManifestEntryPayload]
    let totalBytes: UInt64
    let completeness: String
    let manifestReceipt: PrivateArtifactRecordPayload
    let integrityEvidence: RedactedEvidence

    init(_ value: BackupManifest) {
        id = value.id; operation = value.operation; scope = value.scope; generations = value.generations
        installedApplicationID = value.installedApplicationID; installedKey = value.installedKey
        installedRevision = value.installedRevision.rawValue; originalBundleID = value.originalBundleID
        effectiveBundleID = value.effectiveBundleID; capturedVersion = value.capturedVersion
        capturedBuild = value.capturedBuild; sourceReleaseID = value.sourceReleaseID; deviceID = value.deviceID
        accountID = value.accountID; teamID = value.teamID; helperBundleID = value.helper.effectiveBundleID
        helperVersion = value.helper.version
        helperArtifact = PrivateArtifactRecordPayload(
            id: value.helper.artifact.id, byteCount: value.helper.artifact.byteCount,
            manifestID: value.helper.artifact.manifestID,
            storageReferenceID: value.helper.artifact.storageReferenceID
        )
        helperNonce = value.helperNonce; transferRootID = value.transferRootID; capturedAt = value.capturedAt
        operatingSystemVersion = value.operatingSystemVersion; profileMappingRevision = value.profileMappingRevision
        groupMappingRevision = value.groupMappingRevision
        originalPayload = PrivateArtifactRecordPayload(
            id: value.originalPayload.id, byteCount: value.originalPayload.byteCount,
            manifestID: value.originalPayload.manifestID,
            storageReferenceID: value.originalPayload.storageReferenceID
        )
        originalSigner = value.originalSigner.map(PrivateInstalledSignerPayload.init); appGroups = value.appGroups
        expectedRoots = value.expectedRoots.map(PrivateBackupRootPayload.init)
        capturedRoots = value.capturedRoots.map(PrivateBackupRootPayload.init)
        exclusions = value.exclusions.map(PrivateBackupExclusionPayload.init)
        skippedEntries = value.skippedEntries.map(PrivateBackupSkippedPayload.init)
        entries = value.entries.map(PrivateBackupManifestEntryPayload.init)
        totalBytes = value.totalBytes; completeness = value.completeness.rawValue
        manifestReceipt = PrivateArtifactRecordPayload(
            id: value.manifestReceipt.id, byteCount: value.manifestReceipt.byteCount,
            manifestID: value.manifestReceipt.manifestID,
            storageReferenceID: value.manifestReceipt.storageReferenceID
        )
        integrityEvidence = value.integrityEvidence
    }

    func reconstruct() throws -> BackupManifest {
        guard let completeness = BackupManifestCompleteness(rawValue: completeness) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let helper = try BackupHelperIdentity(
            effectiveBundleID: helperBundleID,
            version: helperVersion,
            artifact: helperArtifact.reconstruct()
        )
        return try BackupManifest(
            restoring: id,
            operation: operation,
            scope: scope,
            generations: generations,
            installedApplicationID: installedApplicationID,
            installedKey: installedKey,
            installedRevision: InstalledApplicationRevision(rawValue: installedRevision),
            originalBundleID: originalBundleID,
            effectiveBundleID: effectiveBundleID,
            capturedVersion: capturedVersion,
            capturedBuild: capturedBuild,
            sourceReleaseID: sourceReleaseID,
            deviceID: deviceID,
            accountID: accountID,
            teamID: teamID,
            helper: helper,
            helperNonce: helperNonce,
            transferRootID: transferRootID,
            capturedAt: capturedAt,
            operatingSystemVersion: operatingSystemVersion,
            profileMappingRevision: profileMappingRevision,
            groupMappingRevision: groupMappingRevision,
            originalPayload: originalPayload.reconstruct(),
            originalSigner: originalSigner.map { $0.reconstruct() },
            appGroups: appGroups,
            expectedRoots: try expectedRoots.map { try $0.reconstruct() },
            capturedRoots: try capturedRoots.map { try $0.reconstruct() },
            exclusions: try exclusions.map { try $0.reconstruct() },
            skippedEntries: try skippedEntries.map { try $0.reconstruct() },
            entries: try entries.map { try $0.reconstruct() },
            totalBytes: totalBytes,
            completeness: completeness,
            manifestReceipt: manifestReceipt.reconstruct(),
            integrityEvidence: integrityEvidence
        )
    }
}

private struct PrivateOperationPlanPayload: Codable, Sendable {
    let kind: String
    let context: FrozenContext
    let requestID: RequestID
    let parentOperationID: OperationID?
    let versionRevision: UInt64
    let versionDigest: ByStoreDomain.SHA256Digest
    let deadlineUptimeNanoseconds: UInt64

    init(_ value: OperationPlan) {
        kind = value.kind.rawValue; context = value.context; requestID = value.requestID
        parentOperationID = value.parentOperationID; versionRevision = value.version.revision
        versionDigest = value.version.digest
        deadlineUptimeNanoseconds = value.deadline.instant.uptimeNanoseconds
    }

    func reconstruct() throws -> OperationPlan {
        guard let kind = OperationKind(rawValue: kind) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try OperationPlan(
            kind: kind,
            context: context,
            requestID: requestID,
            parentOperationID: parentOperationID,
            version: OperationPlanVersion(revision: versionRevision, digest: versionDigest),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptimeNanoseconds))
        )
    }
}

private struct PrivateOperationProgressPayload: Codable, Sendable {
    let completedUnits: UInt64
    let totalUnits: UInt64?
    let sequence: EventSequence
    let estimatedWeight: UInt64?

    init(_ value: OperationProgress) {
        completedUnits = value.completedUnits; totalUnits = value.totalUnits
        sequence = value.sequence; estimatedWeight = value.estimatedWeight
    }

    func reconstruct() throws -> OperationProgress {
        try OperationProgress(
            completedUnits: completedUnits,
            totalUnits: totalUnits,
            sequence: sequence,
            estimatedWeight: estimatedWeight
        )
    }
}

private struct PrivateOperationEffectPayload: Codable, Sendable {
    let intent: PrivateOperationEffectIntentPayload
    let status: String
    let certainty: EffectCertainty?
    let receipt: EffectReceipt?
    let observation: Observation?

    init(_ value: OperationEffect) {
        intent = PrivateOperationEffectIntentPayload(value.intent); status = value.status.rawValue
        certainty = value.certainty; receipt = value.receipt; observation = value.observation
    }

    func reconstruct() throws -> OperationEffect {
        guard let status = OperationEffectStatus(rawValue: status) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try OperationEffect(
            restoring: intent.reconstruct(),
            status: status,
            certainty: certainty,
            receipt: receipt,
            observation: observation
        )
    }
}

private struct PrivateOperationCommitPayload: Codable, Sendable {
    let operationID: OperationID
    let attemptID: AttemptID
    let planRevision: UInt64
    let planDigest: ByStoreDomain.SHA256Digest
    let observedEffectIDs: [EffectID]
    let outcomeDigest: ByStoreDomain.SHA256Digest
    let committedAt: Date

    init(_ value: OperationCommitReceipt) {
        operationID = value.operationID; attemptID = value.attemptID
        planRevision = value.planVersion.revision; planDigest = value.planVersion.digest
        observedEffectIDs = value.observedEffectIDs.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        outcomeDigest = value.outcomeDigest; committedAt = value.committedAt
    }

    func reconstruct() throws -> OperationCommitReceipt {
        guard Set(observedEffectIDs).count == observedEffectIDs.count,
              observedEffectIDs == observedEffectIDs.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return OperationCommitReceipt(
            operationID: operationID,
            attemptID: attemptID,
            planVersion: OperationPlanVersion(revision: planRevision, digest: planDigest),
            observedEffectIDs: Set(observedEffectIDs),
            outcomeDigest: outcomeDigest,
            committedAt: committedAt
        )
    }
}

private struct PrivateDecisionRequestPayload: Codable, Sendable {
    let id: DecisionID
    let operationID: OperationID
    let attemptID: AttemptID
    let generations: ContextGenerations
    let deadlineUptimeNanoseconds: UInt64
    let choices: [String]

    init(_ value: DecisionRequest) {
        id = value.id; operationID = value.operationID; attemptID = value.attemptID
        generations = value.generations; deadlineUptimeNanoseconds = value.deadline.instant.uptimeNanoseconds
        choices = value.choices.map(\.rawValue)
    }

    func reconstruct() throws -> DecisionRequest {
        let choices = try choices.map { rawValue -> DecisionChoice in
            guard let value = DecisionChoice(rawValue: rawValue) else { throw PrivateStoreFailure.make(.integrityFailure) }
            return value
        }
        return try DecisionRequest(
            id: id,
            operationID: operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptimeNanoseconds)),
            choices: choices
        )
    }
}

private struct PrivateOperationPrerequisitePayload: Codable, Sendable {
    let kind: String
    let decision: PrivateDecisionRequestPayload?

    init(_ value: OperationPrerequisite) {
        switch value {
        case .accountSession: kind = "accountSession"; decision = nil
        case .teamSelection: kind = "teamSelection"; decision = nil
        case .deviceReadiness: kind = "deviceReadiness"; decision = nil
        case .runtimeBudget: kind = "runtimeBudget"; decision = nil
        case .capability: kind = "capability"; decision = nil
        case .foregroundInteraction(let request):
            kind = "foregroundInteraction"; decision = PrivateDecisionRequestPayload(request)
        }
    }

    func reconstruct() throws -> OperationPrerequisite {
        switch kind {
        case "accountSession" where decision == nil: .accountSession
        case "teamSelection" where decision == nil: .teamSelection
        case "deviceReadiness" where decision == nil: .deviceReadiness
        case "runtimeBudget" where decision == nil: .runtimeBudget
        case "capability" where decision == nil: .capability
        case "foregroundInteraction" where decision != nil:
            .foregroundInteraction(try decision!.reconstruct())
        default: throw PrivateStoreFailure.make(.integrityFailure)
        }
    }
}

private struct PrivateOperationSnapshotPayload: Codable, Sendable {
    let plan: PrivateOperationPlanPayload
    let attemptID: AttemptID
    let revision: EventSequence
    let state: String
    let phase: String?
    let progress: PrivateOperationProgressPayload
    let effects: [PrivateOperationEffectPayload]
    let cancellationRequested: Bool
    let failure: Failure?
    let completion: PrivateOperationCommitPayload?
    let waitingPrerequisite: PrivateOperationPrerequisitePayload?
    let recoveryReason: String?
    let executionMode: String
    let retryOf: OperationID?

    init(_ value: OperationSnapshot) {
        plan = PrivateOperationPlanPayload(value.plan); attemptID = value.attemptID
        revision = value.revision; state = value.state.rawValue; phase = value.phase?.rawValue
        progress = PrivateOperationProgressPayload(value.progress)
        effects = value.effects.map(PrivateOperationEffectPayload.init)
        cancellationRequested = value.cancellationRequested; failure = value.failure
        completion = value.completion.map(PrivateOperationCommitPayload.init)
        waitingPrerequisite = value.waitingPrerequisite.map(PrivateOperationPrerequisitePayload.init)
        recoveryReason = value.recoveryReason?.rawValue; executionMode = value.executionMode.rawValue
        retryOf = value.retryOf
    }

    func reconstruct() throws -> OperationSnapshot {
        guard let state = OperationState(rawValue: state),
              let executionMode = OperationExecutionMode(rawValue: executionMode) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        let reconstructedPhase: OperationPhase?
        if let phase {
            guard let value = OperationPhase(rawValue: phase) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            reconstructedPhase = value
        } else {
            reconstructedPhase = nil
        }
        let reconstructedRecoveryReason: OperationRecoveryReason?
        if let recoveryReason {
            guard let value = OperationRecoveryReason(rawValue: recoveryReason) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            reconstructedRecoveryReason = value
        } else {
            reconstructedRecoveryReason = nil
        }
        return try OperationSnapshot(
            restoring: plan.reconstruct(),
            attemptID: attemptID,
            revision: revision,
            state: state,
            phase: reconstructedPhase,
            progress: progress.reconstruct(),
            effects: try effects.map { try $0.reconstruct() },
            cancellationRequested: cancellationRequested,
            failure: failure,
            completion: try completion?.reconstruct(),
            waitingPrerequisite: try waitingPrerequisite?.reconstruct(),
            recoveryReason: reconstructedRecoveryReason,
            executionMode: executionMode,
            retryOf: retryOf
        )
    }
}

private struct PrivateProvisioningReceiptPayload: Codable, Sendable {
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let outcome: String
    let certainty: EffectCertainty
    let recovery: String
    let intents: [PrivateOperationEffectIntentPayload]
    let effects: [EffectReceipt]
    let observations: [Observation]
    init(_ value: ProvisioningReceipt) {
        operation = value.operation; scope = value.scope.scope; generations = value.scope.generations
        outcome = value.outcome.rawValue; certainty = value.certainty; recovery = value.recovery.rawValue
        intents = value.intents.map(PrivateOperationEffectIntentPayload.init)
        effects = value.effects; observations = value.observations
    }
    func reconstruct() throws -> ProvisioningReceipt {
        guard let outcome = ProvisioningEffectOutcome(rawValue: outcome),
              let recovery = ProvisioningRecoveryDisposition(rawValue: recovery) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try ProvisioningReceipt(
            operation: operation, scope: AccountTeamScope(scope: scope, generations: generations),
            outcome: outcome, certainty: certainty, recovery: recovery,
            intents: try intents.map { try $0.reconstruct() }, effects: effects, observations: observations
        )
    }
}

private struct PrivateIdentityPolicyPayload: Codable, Sendable {
    let use: String
    let requiresTrustedIssuer: Bool
    let requiresPositiveRevocationEvidence: Bool
    let maximumRevocationEvidenceAgeSeconds: UInt64?
    init(_ value: IdentityPolicy) {
        use = value.use.rawValue
        requiresTrustedIssuer = value.requiresTrustedIssuer
        requiresPositiveRevocationEvidence = value.requiresPositiveRevocationEvidence
        maximumRevocationEvidenceAgeSeconds = value.maximumRevocationEvidenceAgeSeconds
    }
    func reconstruct() throws -> IdentityPolicy {
        guard let use = IdentityUse(rawValue: use) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try IdentityPolicy(
            use: use, requiresTrustedIssuer: requiresTrustedIssuer,
            requiresPositiveRevocationEvidence: requiresPositiveRevocationEvidence,
            maximumRevocationEvidenceAgeSeconds: maximumRevocationEvidenceAgeSeconds
        )
    }
}

private struct PrivateIdentitySelectionPayload: Codable, Sendable {
    let identityID: IdentityID
    let signingKey: SigningIdentityKey
    let keyOwner: KeyOwnerScope
    let keyGenerations: ContextGenerations
    let policy: PrivateIdentityPolicyPayload
    init(_ value: IdentitySelection) {
        identityID = value.identityID; signingKey = value.signingKey; keyOwner = value.keyOwner
        keyGenerations = value.keyGenerations; policy = PrivateIdentityPolicyPayload(value.policy)
    }
    func reconstruct() throws -> IdentitySelection {
        try IdentitySelection(
            identityID: identityID, signingKey: signingKey, keyOwner: keyOwner,
            keyGenerations: keyGenerations, policy: policy.reconstruct()
        )
    }
}

private struct PrivateBundleTargetPayload: Codable, Sendable {
    let path: String
    let kind: String
    let parentPath: String?
    let originalBundleID: OriginalBundleID
    let effectiveBundleID: EffectiveBundleID
    let capabilities: [PrivatePortalCapabilityPayload]
    let appGroups: [PrivateProvisioningGroupPayload]
    let entitlements: [PrivateProvisioningEntitlementPayload]
    init(_ value: BundleTarget) {
        path = value.path.rawValue; kind = value.kind.rawValue; parentPath = value.parentPath?.rawValue
        originalBundleID = value.originalBundleID; effectiveBundleID = value.effectiveBundleID
        capabilities = value.capabilities.map(PrivatePortalCapabilityPayload.init)
        appGroups = value.appGroups.map(PrivateProvisioningGroupPayload.init)
        entitlements = value.entitlements.entries.map(PrivateProvisioningEntitlementPayload.init)
    }
    func reconstruct() throws -> BundleTarget {
        guard let kind = BundleTargetKind(rawValue: kind) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try BundleTarget(
            path: BundleRelativePath(rawValue: path), kind: kind,
            parentPath: try parentPath.map(BundleRelativePath.init(rawValue:)),
            originalBundleID: originalBundleID, effectiveBundleID: effectiveBundleID,
            capabilities: try capabilities.map { try $0.reconstruct() },
            appGroups: try appGroups.map { try $0.reconstruct() },
            entitlements: ProvisioningEntitlements(entries: try entitlements.map { try $0.reconstruct() })
        )
    }
}

private struct PrivateInstalledProfileBindingPayload: Codable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let application: InstalledApplicationKey
    let device: String
    let target: PrivateBundleTargetPayload
    let profileID: ProfileID
    let profileUUID: UUID
    let identity: PrivateIdentitySelectionPayload
    let certificateID: CertificateID
    let revision: UInt64
    init(_ value: InstalledProfileBinding) {
        scope = value.scope.scope; generations = value.scope.generations; application = value.application
        device = value.device.rawValue; target = PrivateBundleTargetPayload(value.target)
        profileID = value.profileID; profileUUID = value.profileUUID
        identity = PrivateIdentitySelectionPayload(value.identity); certificateID = value.certificateID
        revision = value.revision.rawValue
    }
    func reconstruct() throws -> InstalledProfileBinding {
        try InstalledProfileBinding(
            scope: AccountTeamScope(scope: scope, generations: generations), application: application,
            device: PortalDeviceIdentifier(rawValue: device), target: target.reconstruct(),
            profileID: profileID, profileUUID: profileUUID, identity: identity.reconstruct(),
            certificateID: certificateID, revision: ProfileAssignmentRevision(rawValue: revision)
        )
    }
}

private struct PrivateInstalledExtensionPayload: Codable, Sendable {
    let path: String
    let parentPath: String
    let originalBundleID: OriginalBundleID
    let effectiveBundleID: EffectiveBundleID
    let profileID: ProfileID?
    let appGroups: [AccountTeamResourceKey]
    init(_ value: InstalledExtensionRecord) {
        path = value.path.rawValue; parentPath = value.parentPath.rawValue
        originalBundleID = value.originalBundleID; effectiveBundleID = value.effectiveBundleID
        profileID = value.profileID; appGroups = value.appGroups
    }
    func reconstruct() throws -> InstalledExtensionRecord {
        try InstalledExtensionRecord(
            path: BundleRelativePath(rawValue: path), parentPath: BundleRelativePath(rawValue: parentPath),
            originalBundleID: originalBundleID, effectiveBundleID: effectiveBundleID,
            profileID: profileID, appGroups: appGroups
        )
    }
}

private struct PrivateInstalledSignerPayload: Codable, Sendable {
    let identityID: IdentityID
    let signingKey: SigningIdentityKey
    init(_ value: InstalledSignerReference) { identityID = value.identityID; signingKey = value.signingKey }
    func reconstruct() -> InstalledSignerReference { InstalledSignerReference(identityID: identityID, signingKey: signingKey) }
}

private struct PrivateInstalledApplicationPayload: Codable, Sendable {
    let installedApplicationID: InstalledAppID
    let key: InstalledApplicationKey
    let revision: UInt64
    let scope: Scope
    let mainBundlePath: String
    let originalMainBundleID: OriginalBundleID
    let extensions: [PrivateInstalledExtensionPayload]
    let appGroups: [AccountTeamResourceKey]
    let releaseID: ReleaseID?
    let artifactID: ArtifactID?
    let manifestID: ManifestID?
    let signer: PrivateInstalledSignerPayload?
    let profileBindings: [PrivateInstalledProfileBindingPayload]
    let version: String
    let build: String?
    let installedAt: Date
    let lastRefreshAt: Date?
    let expiresAt: Date?
    let activity: String
    let evidence: RedactedEvidence
    private enum Keys: String, CaseIterable {
        case installedApplicationID, key, revision, scope, mainBundlePath, originalMainBundleID, extensions, appGroups
        case releaseID, artifactID, manifestID, signer, profileBindings, version, build, installedAt, lastRefreshAt
        case expiresAt, activity, evidence
    }

    init(_ value: InstalledApplicationRecord) {
        installedApplicationID = value.installedApplicationID; key = value.key; revision = value.revision.rawValue
        scope = value.scope; mainBundlePath = value.mainBundlePath.rawValue
        originalMainBundleID = value.originalMainBundleID
        extensions = value.extensions.map(PrivateInstalledExtensionPayload.init); appGroups = value.appGroups
        releaseID = value.releaseID; artifactID = value.artifactID; manifestID = value.manifestID
        signer = value.signer.map(PrivateInstalledSignerPayload.init)
        profileBindings = value.profileBindings.map(PrivateInstalledProfileBindingPayload.init)
        version = value.version; build = value.build; installedAt = value.installedAt
        lastRefreshAt = value.lastRefreshAt; expiresAt = value.expiresAt
        activity = value.activity.rawValue; evidence = value.evidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting(["releaseID", "artifactID", "manifestID", "signer", "build", "lastRefreshAt", "expiresAt"]),
            allowed: Set(Keys.allCases.map(\.rawValue)), decoder: decoder
        )
        installedApplicationID = try container.decode(InstalledAppID.self, forKey: PrivateStoreCodingKey("installedApplicationID"))
        key = try container.decode(InstalledApplicationKey.self, forKey: PrivateStoreCodingKey("key"))
        revision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("revision"))
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        mainBundlePath = try container.decode(String.self, forKey: PrivateStoreCodingKey("mainBundlePath"))
        originalMainBundleID = try container.decode(OriginalBundleID.self, forKey: PrivateStoreCodingKey("originalMainBundleID"))
        extensions = try container.decode([PrivateInstalledExtensionPayload].self, forKey: PrivateStoreCodingKey("extensions"))
        appGroups = try container.decode([AccountTeamResourceKey].self, forKey: PrivateStoreCodingKey("appGroups"))
        releaseID = try container.decodeIfPresent(ReleaseID.self, forKey: PrivateStoreCodingKey("releaseID"))
        artifactID = try container.decodeIfPresent(ArtifactID.self, forKey: PrivateStoreCodingKey("artifactID"))
        manifestID = try container.decodeIfPresent(ManifestID.self, forKey: PrivateStoreCodingKey("manifestID"))
        signer = try container.decodeIfPresent(PrivateInstalledSignerPayload.self, forKey: PrivateStoreCodingKey("signer"))
        profileBindings = try container.decode([PrivateInstalledProfileBindingPayload].self, forKey: PrivateStoreCodingKey("profileBindings"))
        version = try container.decode(String.self, forKey: PrivateStoreCodingKey("version"))
        build = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("build"))
        installedAt = try container.decode(Date.self, forKey: PrivateStoreCodingKey("installedAt"))
        lastRefreshAt = try container.decodeIfPresent(Date.self, forKey: PrivateStoreCodingKey("lastRefreshAt"))
        expiresAt = try container.decodeIfPresent(Date.self, forKey: PrivateStoreCodingKey("expiresAt"))
        activity = try container.decode(String.self, forKey: PrivateStoreCodingKey("activity"))
        evidence = try container.decode(RedactedEvidence.self, forKey: PrivateStoreCodingKey("evidence"))
    }

    func reconstruct() throws -> InstalledApplicationRecord {
        guard let activity = InstalledApplicationActivity(rawValue: activity) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try InstalledApplicationRecord(
            installedApplicationID: installedApplicationID, key: key,
            revision: InstalledApplicationRevision(rawValue: revision), scope: scope,
            mainBundlePath: BundleRelativePath(rawValue: mainBundlePath), originalMainBundleID: originalMainBundleID,
            extensions: try extensions.map { try $0.reconstruct() }, appGroups: appGroups,
            releaseID: releaseID, artifactID: artifactID, manifestID: manifestID,
            signer: signer?.reconstruct(),
            profileBindings: try profileBindings.map { try $0.reconstruct() },
            version: version, build: build, installedAt: installedAt, lastRefreshAt: lastRefreshAt,
            expiresAt: expiresAt, activity: activity, evidence: evidence
        )
    }
}

private struct PrivateProfileSetPayload: Codable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let operation: OperationIdentity
    let planDigest: ProfilePlanDigest
    let revision: UInt64
    let assignments: [PrivateProfileAssignmentPayload]
    let receipt: PrivateProvisioningReceiptPayload
    init(_ value: ProfileSet) {
        scope = value.scope.scope; generations = value.scope.generations; operation = value.operation
        planDigest = value.planRevision; revision = value.revision
        assignments = value.assignments.map(PrivateProfileAssignmentPayload.init)
        receipt = PrivateProvisioningReceiptPayload(value.receipt)
    }
    func reconstruct() throws -> ProfileSet {
        try ProfileSet(
            scope: AccountTeamScope(scope: scope, generations: generations), operation: operation,
            planRevision: planDigest, revision: revision,
            assignments: try assignments.map { try $0.reconstruct() }, receipt: receipt.reconstruct()
        )
    }
}

private struct PrivatePortalResourceKeyPayload: Codable, Sendable {
    let accountTeam: AccountTeamKey
    let kind: String
    let resourceID: String

    init(_ value: PortalResourceKey) {
        accountTeam = value.accountTeam
        kind = value.kind.rawValue
        resourceID = value.resourceID.rawValue
    }

    func reconstruct() throws -> PortalResourceKey {
        guard let resourceKind = AccountTeamResourceKind(rawValue: kind) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try PortalResourceKey(accountTeam: accountTeam, kind: resourceKind, resourceID: resourceID)
    }
}

// Keep the previous token-bearing payload byte-compatible. An unversioned read is encoded
// explicitly; omission of both fields is corrupt, not an unversioned observation.
private func encodePortalResourceVersion(_ version: PortalResourceVersion) -> (String?, Bool?) {
    switch version {
    case .server(let token): (token.rawValue, nil)
    case .unversioned: (nil, true)
    }
}

private func decodePortalResourceVersion(
    _ revision: String?, unversioned: Bool?
) throws -> PortalResourceVersion {
    switch (revision, unversioned) {
    case (.some(let token), nil): .server(try PortalResourceRevision(rawValue: token))
    case (nil, true?): .unversioned
    default: throw PrivateStoreFailure.make(.integrityFailure)
    }
}

private struct PrivatePortalDevicePayload: Codable, Sendable {
    let key: PrivatePortalResourceKeyPayload
    let identifier: String
    let displayName: String
    let status: String
    let revision: String?
    let unversioned: Bool?
    init(_ value: PortalDeviceDescriptor) {
        key = PrivatePortalResourceKeyPayload(value.key)
        identifier = value.identifier.rawValue
        displayName = value.displayName.rawValue
        status = value.status.rawValue
        (revision, unversioned) = encodePortalResourceVersion(value.version)
    }
    func reconstruct() throws -> PortalDeviceDescriptor {
        guard let status = PortalDeviceStatus(rawValue: status) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try PortalDeviceDescriptor(
            key: key.reconstruct(), identifier: PortalDeviceIdentifier(rawValue: identifier),
            displayName: PortalDisplayName(rawValue: displayName), status: status,
            version: decodePortalResourceVersion(revision, unversioned: unversioned)
        )
    }
}

private struct PrivatePortalCapabilityPayload: Codable, Sendable {
    let identifier: String
    let enabled: Bool
    init(_ value: PortalCapabilitySetting) { identifier = value.identifier.rawValue; enabled = value.enabled }
    func reconstruct() throws -> PortalCapabilitySetting {
        PortalCapabilitySetting(identifier: try PortalCapabilityIdentifier(rawValue: identifier), enabled: enabled)
    }
}

private struct PrivatePortalAppIDPayload: Codable, Sendable {
    let recordID: PortalAppIDRecordID
    let key: PrivatePortalResourceKeyPayload
    let bundleIdentifier: String
    let displayName: String
    let capabilities: [PrivatePortalCapabilityPayload]
    let appGroupKeys: [PrivatePortalResourceKeyPayload]
    let revision: String?
    let unversioned: Bool?
    let registeredByEffectID: EffectID?
    init(_ value: PortalAppIDDescriptor) {
        recordID = value.recordID
        key = PrivatePortalResourceKeyPayload(value.key)
        bundleIdentifier = value.bundleIdentifier.rawValue
        displayName = value.displayName.rawValue
        capabilities = value.capabilities.map(PrivatePortalCapabilityPayload.init)
        appGroupKeys = value.appGroupKeys.map(PrivatePortalResourceKeyPayload.init)
        (revision, unversioned) = encodePortalResourceVersion(value.version)
        registeredByEffectID = value.registeredByEffectID
    }
    func reconstruct() throws -> PortalAppIDDescriptor {
        try PortalAppIDDescriptor(
            recordID: recordID,
            key: key.reconstruct(),
            bundleIdentifier: PortalBundleIdentifier(rawValue: bundleIdentifier),
            displayName: PortalDisplayName(rawValue: displayName),
            capabilities: try capabilities.map { try $0.reconstruct() },
            appGroupKeys: try appGroupKeys.map { try $0.reconstruct() },
            version: decodePortalResourceVersion(revision, unversioned: unversioned),
            registeredByEffectID: registeredByEffectID
        )
    }
}

private struct PrivatePortalAppIDRecordPayload: Codable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let descriptor: PrivatePortalAppIDPayload
    let observedAt: Date
    let tombstoned: Bool

    init(_ value: PortalAppIDRecord) {
        scope = value.scope.scope
        generations = value.scope.generations
        descriptor = PrivatePortalAppIDPayload(value.descriptor)
        observedAt = value.observedAt
        tombstoned = value.tombstoned
    }

    func reconstruct() throws -> PortalAppIDRecord {
        try PortalAppIDRecord(scope: AccountTeamScope(scope: scope, generations: generations),
                              descriptor: descriptor.reconstruct(), observedAt: observedAt, tombstoned: tombstoned)
    }
}

private struct PrivatePortalAppGroupPayload: Codable, Sendable {
    let key: PrivatePortalResourceKeyPayload
    let identifier: String
    let displayName: String
    let revision: String?
    let unversioned: Bool?
    init(_ value: PortalAppGroupDescriptor) {
        key = PrivatePortalResourceKeyPayload(value.key)
        identifier = value.identifier.rawValue
        displayName = value.displayName.rawValue
        (revision, unversioned) = encodePortalResourceVersion(value.version)
    }
    func reconstruct() throws -> PortalAppGroupDescriptor {
        try PortalAppGroupDescriptor(
            key: key.reconstruct(), identifier: PortalGroupIdentifier(rawValue: identifier),
            displayName: PortalDisplayName(rawValue: displayName), version: decodePortalResourceVersion(revision, unversioned: unversioned)
        )
    }
}

private struct PrivatePortalCertificatePayload: Codable, Sendable {
    let key: PrivatePortalResourceKeyPayload
    let certificateID: CertificateID?
    let publicKeyFingerprint: PublicKeyFingerprint?
    let status: String
    let revision: String?
    let unversioned: Bool?
    let expiresAt: Date?
    init(_ value: PortalCertificateDescriptor) {
        key = PrivatePortalResourceKeyPayload(value.key)
        certificateID = value.certificateID
        publicKeyFingerprint = value.publicKeyFingerprint
        status = value.status.rawValue
        (revision, unversioned) = encodePortalResourceVersion(value.version)
        expiresAt = value.expiresAt
    }
    func reconstruct() throws -> PortalCertificateDescriptor {
        guard let status = PortalCertificateStatus(rawValue: status) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try PortalCertificateDescriptor(
            key: key.reconstruct(), certificateID: certificateID, publicKeyFingerprint: publicKeyFingerprint,
            status: status, version: decodePortalResourceVersion(revision, unversioned: unversioned), expiresAt: expiresAt
        )
    }
}

private struct PrivatePortalProfilePayload: Codable, Sendable {
    let key: PrivatePortalResourceKeyPayload
    let profileID: ProfileID?
    let profileUUID: UUID?
    let bundleIdentifier: String?
    let certificateIDs: [CertificateID]
    let certificateKeys: [PrivatePortalResourceKeyPayload]
    let deviceKeys: [PrivatePortalResourceKeyPayload]
    let appGroupKeys: [PrivatePortalResourceKeyPayload]
    let revision: String?
    let unversioned: Bool?
    let expiresAt: Date?
    init(_ value: PortalProfileDescriptor) {
        key = PrivatePortalResourceKeyPayload(value.key)
        profileID = value.profileID
        profileUUID = value.profileUUID
        bundleIdentifier = value.bundleIdentifier?.rawValue
        certificateIDs = value.certificateIDs
        certificateKeys = value.certificateKeys.map(PrivatePortalResourceKeyPayload.init)
        deviceKeys = value.deviceKeys.map(PrivatePortalResourceKeyPayload.init)
        appGroupKeys = value.appGroupKeys.map(PrivatePortalResourceKeyPayload.init)
        (revision, unversioned) = encodePortalResourceVersion(value.version)
        expiresAt = value.expiresAt
    }
    func reconstruct() throws -> PortalProfileDescriptor {
        try PortalProfileDescriptor(
            key: key.reconstruct(), profileID: profileID, profileUUID: profileUUID,
            bundleIdentifier: try bundleIdentifier.map(PortalBundleIdentifier.init(rawValue:)),
            certificateIDs: certificateIDs,
            certificateKeys: try certificateKeys.map { try $0.reconstruct() },
            deviceKeys: try deviceKeys.map { try $0.reconstruct() },
            appGroupKeys: try appGroupKeys.map { try $0.reconstruct() },
            version: decodePortalResourceVersion(revision, unversioned: unversioned), expiresAt: expiresAt
        )
    }
}

private struct PrivatePortalResourcePayload: Codable, Sendable {
    let kind: String
    let value: Data
    private enum Keys: String, CaseIterable { case kind, value }

    init(_ resource: PortalResource) throws {
        switch resource {
        case .device(let descriptor):
            kind = PortalResourceKind.device.rawValue
            value = try PrivatePersistenceKey.encode(PrivatePortalDevicePayload(descriptor))
        case .appID(let descriptor):
            kind = PortalResourceKind.appID.rawValue
            value = try PrivatePersistenceKey.encode(PrivatePortalAppIDPayload(descriptor))
        case .appGroup(let descriptor):
            kind = PortalResourceKind.appGroup.rawValue
            value = try PrivatePersistenceKey.encode(PrivatePortalAppGroupPayload(descriptor))
        case .certificate(let descriptor):
            kind = PortalResourceKind.certificate.rawValue
            value = try PrivatePersistenceKey.encode(PrivatePortalCertificatePayload(descriptor))
        case .profile(let descriptor):
            kind = PortalResourceKind.profile.rawValue
            value = try PrivatePersistenceKey.encode(PrivatePortalProfilePayload(descriptor))
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        value = try container.decode(Data.self, forKey: PrivateStoreCodingKey("value"))
        guard PortalResourceKind(rawValue: kind) != nil, value.count <= PrivateStore.maximumEncodedRecordBytes else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid Portal resource payload."))
        }
    }

    func reconstruct() throws -> PortalResource {
        switch kind {
        case PortalResourceKind.device.rawValue: .device(try PrivatePersistenceKey.decode(PrivatePortalDevicePayload.self, from: value).reconstruct())
        case PortalResourceKind.appID.rawValue: .appID(try PrivatePersistenceKey.decode(PrivatePortalAppIDPayload.self, from: value).reconstruct())
        case PortalResourceKind.appGroup.rawValue: .appGroup(try PrivatePersistenceKey.decode(PrivatePortalAppGroupPayload.self, from: value).reconstruct())
        case PortalResourceKind.certificate.rawValue: .certificate(try PrivatePersistenceKey.decode(PrivatePortalCertificatePayload.self, from: value).reconstruct())
        case PortalResourceKind.profile.rawValue: .profile(try PrivatePersistenceKey.decode(PrivatePortalProfilePayload.self, from: value).reconstruct())
        default: throw PrivateStoreFailure.make(.integrityFailure)
        }
    }
}

private struct PrivatePortalPagePayload: Codable, Sendable {
    let offset: UInt32
    let limit: UInt16
    init(_ value: PortalPageRequest) { offset = value.offset; limit = value.limit }
    func reconstruct() throws -> PortalPageRequest { try PortalPageRequest(offset: offset, limit: limit) }
}

private struct PrivatePortalSnapshotPayload: Codable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let kind: String
    let revision: UInt64
    let page: PrivatePortalPagePayload
    let resources: [PrivatePortalResourcePayload]
    let nextPage: PrivatePortalPagePayload?
    let fetchedAt: Date
    private enum Keys: String, CaseIterable { case scope, generations, kind, revision, page, resources, nextPage, fetchedAt }

    init(_ value: PortalSnapshot) throws {
        scope = value.scope.scope
        generations = value.scope.generations
        kind = value.kind.rawValue
        revision = value.revision.rawValue
        page = PrivatePortalPagePayload(value.page)
        resources = try value.resources.map(PrivatePortalResourcePayload.init)
        nextPage = value.nextPage.map(PrivatePortalPagePayload.init)
        fetchedAt = value.fetchedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting(["nextPage"]),
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        generations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("generations"))
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        revision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("revision"))
        page = try container.decode(PrivatePortalPagePayload.self, forKey: PrivateStoreCodingKey("page"))
        resources = try container.decode([PrivatePortalResourcePayload].self, forKey: PrivateStoreCodingKey("resources"))
        nextPage = try container.decodeIfPresent(PrivatePortalPagePayload.self, forKey: PrivateStoreCodingKey("nextPage"))
        fetchedAt = try container.decode(Date.self, forKey: PrivateStoreCodingKey("fetchedAt"))
    }

    func reconstruct() throws -> PortalSnapshot {
        guard let kind = PortalResourceKind(rawValue: kind) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try PortalSnapshot(
            scope: AccountTeamScope(scope: scope, generations: generations),
            kind: kind,
            revision: PortalSnapshotRevision(rawValue: revision),
            page: page.reconstruct(),
            resources: try resources.map { try $0.reconstruct() },
            nextPage: try nextPage?.reconstruct(),
            fetchedAt: fetchedAt
        )
    }
}

private struct PrivateCatalogTextPayload: Codable, Sendable {
    let value: String
    init(_ value: CatalogText) { self.value = value.value }
    func reconstruct() throws -> CatalogText { try CatalogText(value) }
}

private struct PrivateCatalogPermissionPayload: Codable, Sendable {
    let identifier: PrivateCatalogTextPayload
    let explanation: PrivateCatalogTextPayload?
    init(_ value: CatalogPermission) {
        identifier = PrivateCatalogTextPayload(value.identifier)
        explanation = value.explanation.map(PrivateCatalogTextPayload.init)
    }
    func reconstruct() throws -> CatalogPermission {
        try CatalogPermission(identifier: identifier.reconstruct(), explanation: explanation?.reconstruct())
    }
}

private struct PrivateCatalogArtworkPayload: Codable, Sendable {
    let url: URL
    let accessibilityLabel: PrivateCatalogTextPayload?
    init(_ value: CatalogArtwork) {
        url = value.url
        accessibilityLabel = value.accessibilityLabel.map(PrivateCatalogTextPayload.init)
    }
    func reconstruct() throws -> CatalogArtwork {
        try CatalogArtwork(url: url, accessibilityLabel: accessibilityLabel?.reconstruct())
    }
}

private struct PrivateCatalogNewsPayload: Codable, Sendable {
    let identifier: PrivateCatalogTextPayload
    let title: PrivateCatalogTextPayload
    let body: PrivateCatalogTextPayload
    let publishedAt: Date?
    let link: URL?
    init(_ value: CatalogNewsItem) {
        identifier = PrivateCatalogTextPayload(value.identifier)
        title = PrivateCatalogTextPayload(value.title)
        body = PrivateCatalogTextPayload(value.body)
        publishedAt = value.publishedAt
        link = value.link
    }
    func reconstruct() throws -> CatalogNewsItem {
        try CatalogNewsItem(
            identifier: identifier.reconstruct(), title: title.reconstruct(), body: body.reconstruct(),
            publishedAt: publishedAt, link: link
        )
    }
}

private struct PrivateCatalogOSRangePayload: Codable, Sendable {
    let minimum: String?
    let maximum: String?
    init(_ value: CatalogOSRange) {
        minimum = value.minimum?.description
        maximum = value.maximum?.description
    }
    func reconstruct() throws -> CatalogOSRange {
        try CatalogOSRange(
            minimum: minimum.map(CatalogOSVersion.init),
            maximum: maximum.map(CatalogOSVersion.init)
        )
    }
}

private struct PrivateCatalogPledgePayload: Codable, Sendable {
    let isRequired: Bool
    let link: URL?
    init(_ value: CatalogPledgeMetadata) { isRequired = value.isRequired; link = value.link }
    func reconstruct() throws -> CatalogPledgeMetadata { try CatalogPledgeMetadata(isRequired: isRequired, link: link) }
}

private struct PrivateCatalogMarketplacePayload: Codable, Sendable {
    let isMarketplace: Bool
    let link: URL?
    init(_ value: CatalogMarketplaceMetadata) { isMarketplace = value.isMarketplace; link = value.link }
    func reconstruct() throws -> CatalogMarketplaceMetadata { try CatalogMarketplaceMetadata(isMarketplace: isMarketplace, link: link) }
}

private struct PrivateCatalogApplicationPayload: Codable, Sendable {
    let id: SourceAppID
    let key: SourceApplicationKey
    let sourceRevision: UInt64
    let sourceGeneration: SourceGeneration
    let corpusDigest: ByStoreDomain.SHA256Digest
    let name: PrivateCatalogTextPayload
    let developer: PrivateCatalogTextPayload?
    let subtitle: PrivateCatalogTextPayload?
    let localizedDescription: PrivateCatalogTextPayload?
    let websiteURL: URL?
    let permissions: [PrivateCatalogPermissionPayload]
    let screenshots: [PrivateCatalogArtworkPayload]
    let news: [PrivateCatalogNewsPayload]
    let operatingSystems: PrivateCatalogOSRangePayload
    let pledge: PrivateCatalogPledgePayload
    let marketplace: PrivateCatalogMarketplacePayload

    private enum Keys: String, CaseIterable {
        case id, key, sourceRevision, sourceGeneration, corpusDigest, name, developer, subtitle
        case localizedDescription, websiteURL, permissions, screenshots, news, operatingSystems, pledge, marketplace
    }

    init(_ value: SourceApplication) {
        id = value.id
        key = value.key
        sourceRevision = value.revision.revision
        sourceGeneration = value.revision.sourceGeneration
        corpusDigest = value.revision.corpusDigest
        name = PrivateCatalogTextPayload(value.name)
        developer = value.developer.map(PrivateCatalogTextPayload.init)
        subtitle = value.subtitle.map(PrivateCatalogTextPayload.init)
        localizedDescription = value.localizedDescription.map(PrivateCatalogTextPayload.init)
        websiteURL = value.websiteURL
        permissions = value.permissions.map(PrivateCatalogPermissionPayload.init)
        screenshots = value.screenshots.map(PrivateCatalogArtworkPayload.init)
        news = value.news.map(PrivateCatalogNewsPayload.init)
        operatingSystems = PrivateCatalogOSRangePayload(value.operatingSystems)
        pledge = PrivateCatalogPledgePayload(value.pledge)
        marketplace = PrivateCatalogMarketplacePayload(value.marketplace)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting(["developer", "subtitle", "localizedDescription", "websiteURL"]),
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        id = try container.decode(SourceAppID.self, forKey: PrivateStoreCodingKey("id"))
        key = try container.decode(SourceApplicationKey.self, forKey: PrivateStoreCodingKey("key"))
        sourceRevision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("sourceRevision"))
        sourceGeneration = try container.decode(SourceGeneration.self, forKey: PrivateStoreCodingKey("sourceGeneration"))
        corpusDigest = try container.decode(ByStoreDomain.SHA256Digest.self, forKey: PrivateStoreCodingKey("corpusDigest"))
        name = try container.decode(PrivateCatalogTextPayload.self, forKey: PrivateStoreCodingKey("name"))
        developer = try container.decodeIfPresent(PrivateCatalogTextPayload.self, forKey: PrivateStoreCodingKey("developer"))
        subtitle = try container.decodeIfPresent(PrivateCatalogTextPayload.self, forKey: PrivateStoreCodingKey("subtitle"))
        localizedDescription = try container.decodeIfPresent(PrivateCatalogTextPayload.self, forKey: PrivateStoreCodingKey("localizedDescription"))
        websiteURL = try container.decodeIfPresent(URL.self, forKey: PrivateStoreCodingKey("websiteURL"))
        permissions = try container.decode([PrivateCatalogPermissionPayload].self, forKey: PrivateStoreCodingKey("permissions"))
        screenshots = try container.decode([PrivateCatalogArtworkPayload].self, forKey: PrivateStoreCodingKey("screenshots"))
        news = try container.decode([PrivateCatalogNewsPayload].self, forKey: PrivateStoreCodingKey("news"))
        operatingSystems = try container.decode(PrivateCatalogOSRangePayload.self, forKey: PrivateStoreCodingKey("operatingSystems"))
        pledge = try container.decode(PrivateCatalogPledgePayload.self, forKey: PrivateStoreCodingKey("pledge"))
        marketplace = try container.decode(PrivateCatalogMarketplacePayload.self, forKey: PrivateStoreCodingKey("marketplace"))
    }

    func reconstruct() throws -> SourceApplication {
        try SourceApplication(
            id: id,
            key: key,
            revision: CatalogRevision(
                sourceID: key.sourceID,
                revision: sourceRevision,
                sourceGeneration: sourceGeneration,
                corpusDigest: corpusDigest
            ),
            name: name.reconstruct(),
            developer: try developer?.reconstruct(),
            subtitle: try subtitle?.reconstruct(),
            localizedDescription: try localizedDescription?.reconstruct(),
            websiteURL: websiteURL,
            permissions: try permissions.map { try $0.reconstruct() },
            screenshots: try screenshots.map { try $0.reconstruct() },
            news: try news.map { try $0.reconstruct() },
            operatingSystems: operatingSystems.reconstruct(),
            pledge: pledge.reconstruct(),
            marketplace: marketplace.reconstruct()
        )
    }
}

private struct PrivateNotificationContextPayload: Codable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let sourceGeneration: SourceGeneration?
    let notificationGeneration: NotificationGeneration

    init(_ value: NotificationContext) {
        scope = value.scope
        generations = value.generations
        sourceGeneration = value.sourceGeneration
        notificationGeneration = value.notificationGeneration
    }

    func reconstruct() throws -> NotificationContext {
        try NotificationContext(
            scope: scope,
            generations: generations,
            sourceGeneration: sourceGeneration,
            notificationGeneration: notificationGeneration
        )
    }
}

private struct PrivateNotificationRevisionPayload: Codable, Sendable {
    let sourceID: SourceID
    let revision: UInt64
    let sourceGeneration: SourceGeneration
    let corpusDigest: ByStoreDomain.SHA256Digest

    init(_ value: CatalogRevision) {
        sourceID = value.sourceID
        revision = value.revision
        sourceGeneration = value.sourceGeneration
        corpusDigest = value.corpusDigest
    }

    func reconstruct() -> CatalogRevision {
        CatalogRevision(sourceID: sourceID, revision: revision, sourceGeneration: sourceGeneration, corpusDigest: corpusDigest)
    }
}

private struct PrivateNotificationBindingPayload: Codable, Sendable {
    let installedApplicationID: InstalledAppID
    let key: InstalledApplicationKey
    let revision: UInt64

    init(_ value: InstalledApplicationRevisionBinding) {
        installedApplicationID = value.installedApplicationID
        key = value.key
        revision = value.revision.rawValue
    }

    func reconstruct() throws -> InstalledApplicationRevisionBinding {
        InstalledApplicationRevisionBinding(
            installedApplicationID: installedApplicationID,
            key: key,
            revision: try InstalledApplicationRevision(rawValue: revision)
        )
    }
}

private struct PrivateNotificationSubjectPayload: Codable, Sendable {
    let kind: String
    let installed: PrivateNotificationBindingPayload?
    let catalogSourceID: SourceID?
    let catalogApplicationID: SourceAppID?
    let catalogRevision: PrivateNotificationRevisionPayload?
    let deviceID: DeviceID?
    let operation: OperationIdentity?

    init(_ value: NotificationSubjectReference) {
        switch value {
        case .installedApplication(let binding):
            kind = "installedApplication"; installed = PrivateNotificationBindingPayload(binding)
            catalogSourceID = nil; catalogApplicationID = nil; catalogRevision = nil; deviceID = nil; operation = nil
        case .catalogApplication(let sourceID, let applicationID, let revision):
            kind = "catalogApplication"; installed = nil; catalogSourceID = sourceID
            catalogApplicationID = applicationID; catalogRevision = PrivateNotificationRevisionPayload(revision)
            deviceID = nil; operation = nil
        case .device(let value):
            kind = "device"; installed = nil; catalogSourceID = nil; catalogApplicationID = nil
            catalogRevision = nil; deviceID = value; operation = nil
        case .operation(let value):
            kind = "operation"; installed = nil; catalogSourceID = nil; catalogApplicationID = nil
            catalogRevision = nil; deviceID = nil; operation = value
        }
    }

    private enum Keys: String, CaseIterable { case kind, installed, catalogSourceID, catalogApplicationID, catalogRevision, deviceID, operation }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(container, required: ["kind"], allowed: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        installed = try container.decodeIfPresent(PrivateNotificationBindingPayload.self, forKey: PrivateStoreCodingKey("installed"))
        catalogSourceID = try container.decodeIfPresent(SourceID.self, forKey: PrivateStoreCodingKey("catalogSourceID"))
        catalogApplicationID = try container.decodeIfPresent(SourceAppID.self, forKey: PrivateStoreCodingKey("catalogApplicationID"))
        catalogRevision = try container.decodeIfPresent(PrivateNotificationRevisionPayload.self, forKey: PrivateStoreCodingKey("catalogRevision"))
        deviceID = try container.decodeIfPresent(DeviceID.self, forKey: PrivateStoreCodingKey("deviceID"))
        operation = try container.decodeIfPresent(OperationIdentity.self, forKey: PrivateStoreCodingKey("operation"))
        _ = try reconstruct()
    }

    func reconstruct() throws -> NotificationSubjectReference {
        switch kind {
        case "installedApplication":
            guard let installed, catalogSourceID == nil, catalogApplicationID == nil, catalogRevision == nil, deviceID == nil, operation == nil else { throw Self.invalid() }
            return .installedApplication(try installed.reconstruct())
        case "catalogApplication":
            guard installed == nil, let catalogSourceID, let catalogApplicationID, let catalogRevision, deviceID == nil, operation == nil,
                  catalogRevision.sourceID == catalogSourceID else { throw Self.invalid() }
            return .catalogApplication(sourceID: catalogSourceID, applicationID: catalogApplicationID, revision: catalogRevision.reconstruct())
        case "device":
            guard installed == nil, catalogSourceID == nil, catalogApplicationID == nil, catalogRevision == nil, let deviceID, operation == nil else { throw Self.invalid() }
            return .device(deviceID)
        case "operation":
            guard installed == nil, catalogSourceID == nil, catalogApplicationID == nil, catalogRevision == nil, deviceID == nil, let operation else { throw Self.invalid() }
            return .operation(operation)
        default: throw Self.invalid()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(kind, forKey: PrivateStoreCodingKey("kind"))
        try container.encodeIfPresent(installed, forKey: PrivateStoreCodingKey("installed"))
        try container.encodeIfPresent(catalogSourceID, forKey: PrivateStoreCodingKey("catalogSourceID"))
        try container.encodeIfPresent(catalogApplicationID, forKey: PrivateStoreCodingKey("catalogApplicationID"))
        try container.encodeIfPresent(catalogRevision, forKey: PrivateStoreCodingKey("catalogRevision"))
        try container.encodeIfPresent(deviceID, forKey: PrivateStoreCodingKey("deviceID"))
        try container.encodeIfPresent(operation, forKey: PrivateStoreCodingKey("operation"))
    }

    private static func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateNotificationRoutePayload: Codable, Sendable {
    let kind: String
    let installedApplicationID: InstalledAppID?
    let sourceApplicationID: SourceAppID?
    let operationID: OperationID?

    init(_ value: NotificationRoutingIntent) {
        switch value {
        case .installedApplication(let id): kind = "installedApplication"; installedApplicationID = id; sourceApplicationID = nil; operationID = nil
        case .catalogApplication(let id): kind = "catalogApplication"; installedApplicationID = nil; sourceApplicationID = id; operationID = nil
        case .operationDetails(let id): kind = "operationDetails"; installedApplicationID = nil; sourceApplicationID = nil; operationID = id
        case .notificationSettings: kind = "notificationSettings"; installedApplicationID = nil; sourceApplicationID = nil; operationID = nil
        case .none: kind = "none"; installedApplicationID = nil; sourceApplicationID = nil; operationID = nil
        }
    }

    private enum Keys: String, CaseIterable { case kind, installedApplicationID, sourceApplicationID, operationID }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(container, required: ["kind"], allowed: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        installedApplicationID = try container.decodeIfPresent(InstalledAppID.self, forKey: PrivateStoreCodingKey("installedApplicationID"))
        sourceApplicationID = try container.decodeIfPresent(SourceAppID.self, forKey: PrivateStoreCodingKey("sourceApplicationID"))
        operationID = try container.decodeIfPresent(OperationID.self, forKey: PrivateStoreCodingKey("operationID"))
        _ = try reconstruct()
    }

    func reconstruct() throws -> NotificationRoutingIntent {
        switch kind {
        case "installedApplication": guard let id = installedApplicationID, sourceApplicationID == nil, operationID == nil else { throw Self.invalid() }; return .installedApplication(id)
        case "catalogApplication": guard installedApplicationID == nil, let id = sourceApplicationID, operationID == nil else { throw Self.invalid() }; return .catalogApplication(id)
        case "operationDetails": guard installedApplicationID == nil, sourceApplicationID == nil, let id = operationID else { throw Self.invalid() }; return .operationDetails(id)
        case "notificationSettings": guard installedApplicationID == nil, sourceApplicationID == nil, operationID == nil else { throw Self.invalid() }; return .notificationSettings
        case "none": guard installedApplicationID == nil, sourceApplicationID == nil, operationID == nil else { throw Self.invalid() }; return .none
        default: throw Self.invalid()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(kind, forKey: PrivateStoreCodingKey("kind"))
        try container.encodeIfPresent(installedApplicationID, forKey: PrivateStoreCodingKey("installedApplicationID"))
        try container.encodeIfPresent(sourceApplicationID, forKey: PrivateStoreCodingKey("sourceApplicationID"))
        try container.encodeIfPresent(operationID, forKey: PrivateStoreCodingKey("operationID"))
    }

    private static func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateAuthorizationRequestPayload: Codable, Sendable {
    let requestID: RequestID
    let context: PrivateNotificationContextPayload
    let deadlineNanoseconds: UInt64
    let mode: String
    let actionRequestID: RequestID?
    let interactionPolicy: InteractionPolicy

    init(_ value: AuthorizationRequest) {
        requestID = value.requestID; context = PrivateNotificationContextPayload(value.context)
        deadlineNanoseconds = value.deadline.instant.uptimeNanoseconds; interactionPolicy = value.interactionPolicy
        switch value.mode {
        case .observeCurrent: mode = "observeCurrent"; actionRequestID = nil
        case .requestAfterUserAction(let id): mode = "requestAfterUserAction"; actionRequestID = id
        }
    }

    func reconstruct() throws -> AuthorizationRequest {
        let selectedMode: AuthorizationRequestMode
        switch mode {
        case "observeCurrent": guard actionRequestID == nil else { throw invalid() }; selectedMode = .observeCurrent
        case "requestAfterUserAction": guard let actionRequestID else { throw invalid() }; selectedMode = .requestAfterUserAction(actionRequestID)
        default: throw invalid()
        }
        return try AuthorizationRequest(
            requestID: requestID,
            context: context.reconstruct(),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineNanoseconds)),
            mode: selectedMode,
            interactionPolicy: interactionPolicy
        )
    }

    private func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateAuthorizationObservationPayload: Codable, Sendable {
    let requestID: RequestID
    let context: PrivateNotificationContextPayload
    let status: String
    let permissions: [String]
    let observedAtNanoseconds: UInt64
    let evidence: RedactedEvidence

    init(_ value: AuthorizationObservation) {
        requestID = value.requestID; context = PrivateNotificationContextPayload(value.context)
        status = value.status.rawValue; permissions = value.permissions.map(\.rawValue).sorted()
        observedAtNanoseconds = value.observedAt.uptimeNanoseconds; evidence = value.evidence
    }

    func reconstruct() throws -> AuthorizationObservation {
        guard let statusValue = NotificationAuthorizationStatus(rawValue: status) else { throw invalid() }
        let permissionValues = try permissions.map { raw -> NotificationPermission in
            guard let value = NotificationPermission(rawValue: raw) else { throw invalid() }
            return value
        }
        guard Set(permissionValues).count == permissionValues.count,
              permissionValues.map(\.rawValue).sorted() == permissions else { throw invalid() }
        return try AuthorizationObservation(
            requestID: requestID,
            context: context.reconstruct(),
            status: statusValue,
            permissions: Set(permissionValues),
            observedAt: MonotonicInstant(uptimeNanoseconds: observedAtNanoseconds),
            evidence: evidence
        )
    }

    private func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateNotificationRequestPayload: Codable, Sendable {
    let id: NotificationID
    let idempotencyKey: RequestID
    let context: PrivateNotificationContextPayload
    let subject: PrivateNotificationSubjectPayload
    let kind: String
    let copy: String
    let routingIntent: PrivateNotificationRoutePayload
    let requiredPermissions: [String]
    let fireAt: Date
    let expiresAt: Date
    let deadlineNanoseconds: UInt64

    init(_ value: NotificationRequest) {
        id = value.id; idempotencyKey = value.idempotencyKey; context = PrivateNotificationContextPayload(value.context)
        subject = PrivateNotificationSubjectPayload(value.subject); kind = value.kind.rawValue; copy = value.copy.rawValue
        routingIntent = PrivateNotificationRoutePayload(value.routingIntent)
        requiredPermissions = value.requiredPermissions.map(\.rawValue).sorted()
        fireAt = value.schedule.fireAt; expiresAt = value.schedule.expiresAt
        deadlineNanoseconds = value.deadline.instant.uptimeNanoseconds
    }

    func reconstruct() throws -> NotificationRequest {
        guard let kindValue = NotificationKind(rawValue: kind), let copyValue = NotificationCopy(rawValue: copy) else { throw invalid() }
        let permissions = try requiredPermissions.map { raw -> NotificationPermission in
            guard let value = NotificationPermission(rawValue: raw) else { throw invalid() }
            return value
        }
        guard Set(permissions).count == permissions.count,
              permissions.map(\.rawValue).sorted() == requiredPermissions else { throw invalid() }
        return try NotificationRequest(
            id: id,
            idempotencyKey: idempotencyKey,
            context: context.reconstruct(),
            subject: subject.reconstruct(),
            kind: kindValue,
            copy: copyValue,
            routingIntent: routingIntent.reconstruct(),
            requiredPermissions: Set(permissions),
            schedule: NotificationScheduleConstraints(fireAt: fireAt, expiresAt: expiresAt),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineNanoseconds))
        )
    }

    private func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateNotificationProjectionPayload: Codable, Sendable {
    let idempotencyKey: RequestID
    let context: PrivateNotificationContextPayload
    let revision: UInt64
    let authorizationRequest: PrivateAuthorizationRequestPayload
    let authorization: PrivateAuthorizationObservationPayload
    let requests: [PrivateNotificationRequestPayload]
    let deadlineNanoseconds: UInt64

    init(_ value: NotificationProjection) {
        idempotencyKey = value.idempotencyKey; context = PrivateNotificationContextPayload(value.context)
        revision = value.revision.rawValue; authorizationRequest = PrivateAuthorizationRequestPayload(value.authorizationRequest)
        authorization = PrivateAuthorizationObservationPayload(value.authorization)
        requests = value.requests.map(PrivateNotificationRequestPayload.init)
        deadlineNanoseconds = value.deadline.instant.uptimeNanoseconds
    }

    func reconstruct() throws -> NotificationProjection {
        try NotificationProjection(
            idempotencyKey: idempotencyKey,
            context: context.reconstruct(),
            revision: ProjectionRevision(rawValue: revision),
            authorizationRequest: authorizationRequest.reconstruct(),
            authorization: authorization.reconstruct(),
            requests: try requests.map { try $0.reconstruct() },
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineNanoseconds))
        )
    }
}

private struct PrivateWidgetIconPayload: Codable, Sendable {
    let digest: ByStoreDomain.SHA256Digest
    let pixelWidth: UInt16
    let pixelHeight: UInt16

    init(_ value: WidgetIconReference) {
        digest = value.digest; pixelWidth = value.pixelWidth; pixelHeight = value.pixelHeight
    }

    func reconstruct() throws -> WidgetIconReference {
        try WidgetIconReference(digest: digest, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }
}

private struct PrivateWidgetApplicationPayload: Codable, Sendable {
    let installedApplicationID: InstalledAppID
    let key: InstalledApplicationKey
    let revision: UInt64
    let displayName: String
    let icon: PrivateWidgetIconPayload?
    let installedVersion: ReleaseVersion?
    let expiresAt: Date?
    let activity: String
    let updateStatus: String
    let availableVersion: ReleaseVersion?

    init(_ value: WidgetApplicationSnapshot) {
        installedApplicationID = value.installedApplicationID; key = value.key; revision = value.revision.rawValue
        displayName = value.displayName.value; icon = value.icon.map(PrivateWidgetIconPayload.init)
        installedVersion = value.installedVersion; expiresAt = value.expiresAt; activity = value.activity.rawValue
        switch value.updateStatus {
        case .current: updateStatus = "current"; availableVersion = nil
        case .available(let version): updateStatus = "available"; availableVersion = version
        case .checking: updateStatus = "checking"; availableVersion = nil
        case .unknown: updateStatus = "unknown"; availableVersion = nil
        case .unavailable: updateStatus = "unavailable"; availableVersion = nil
        }
    }

    func reconstruct() throws -> WidgetApplicationSnapshot {
        guard let activityValue = WidgetApplicationActivity(rawValue: activity) else { throw invalid() }
        let status: WidgetUpdateStatus
        switch updateStatus {
        case "current": guard availableVersion == nil else { throw invalid() }; status = .current
        case "available": guard let availableVersion else { throw invalid() }; status = .available(availableVersion)
        case "checking": guard availableVersion == nil else { throw invalid() }; status = .checking
        case "unknown": guard availableVersion == nil else { throw invalid() }; status = .unknown
        case "unavailable": guard availableVersion == nil else { throw invalid() }; status = .unavailable
        default: throw invalid()
        }
        return try WidgetApplicationSnapshot(
            installedApplicationID: installedApplicationID,
            key: key,
            revision: InstalledApplicationRevision(rawValue: revision),
            displayName: WidgetPresentationText(displayName),
            icon: try icon?.reconstruct(),
            installedVersion: installedVersion,
            expiresAt: expiresAt,
            activity: activityValue,
            updateStatus: status
        )
    }

    private func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateWidgetOperationPayload: Codable, Sendable {
    let identity: OperationIdentity
    let kind: String
    let state: String
    let certainty: String
    let scope: Scope
    let scopeGeneration: ScopeGeneration
    let generations: ContextGenerations
    let committedAt: Date?
    let commitReceipt: PrivateOperationCommitPayload?
    let issue: String?

    private enum Keys: String, CaseIterable {
        case identity, kind, state, certainty, scope, scopeGeneration, generations, committedAt, commitReceipt, issue
    }

    init(_ value: WidgetOperationSummary) throws {
        identity = value.identity; kind = value.kind.rawValue; state = value.state.rawValue
        certainty = value.certainty.rawValue; scope = value.scope; scopeGeneration = value.scopeGeneration
        generations = value.generations; committedAt = value.committedAt
        commitReceipt = value.commitReceipt.map(PrivateOperationCommitPayload.init)
        issue = value.issue?.rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let required = Set(["identity", "kind", "state", "certainty", "scope", "scopeGeneration", "generations"])
        let allowed = Set(Keys.allCases.map(\.rawValue))
        try requireKeySet(container, required: required, allowed: allowed, decoder: decoder)
        identity = try container.decode(OperationIdentity.self, forKey: PrivateStoreCodingKey("identity"))
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        state = try container.decode(String.self, forKey: PrivateStoreCodingKey("state"))
        certainty = try container.decode(String.self, forKey: PrivateStoreCodingKey("certainty"))
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        scopeGeneration = try container.decode(ScopeGeneration.self, forKey: PrivateStoreCodingKey("scopeGeneration"))
        generations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("generations"))
        committedAt = try container.decodeIfPresent(Date.self, forKey: PrivateStoreCodingKey("committedAt"))
        commitReceipt = try container.decodeIfPresent(PrivateOperationCommitPayload.self, forKey: PrivateStoreCodingKey("commitReceipt"))
        issue = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("issue"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(identity, forKey: PrivateStoreCodingKey("identity"))
        try container.encode(kind, forKey: PrivateStoreCodingKey("kind"))
        try container.encode(state, forKey: PrivateStoreCodingKey("state"))
        try container.encode(certainty, forKey: PrivateStoreCodingKey("certainty"))
        try container.encode(scope, forKey: PrivateStoreCodingKey("scope"))
        try container.encode(scopeGeneration, forKey: PrivateStoreCodingKey("scopeGeneration"))
        try container.encode(generations, forKey: PrivateStoreCodingKey("generations"))
        try container.encodeIfPresent(committedAt, forKey: PrivateStoreCodingKey("committedAt"))
        try container.encodeIfPresent(commitReceipt, forKey: PrivateStoreCodingKey("commitReceipt"))
        try container.encodeIfPresent(issue, forKey: PrivateStoreCodingKey("issue"))
    }

    func reconstruct() throws -> WidgetOperationSummary {
        guard let kindValue = OperationKind(rawValue: kind),
              let stateValue = OperationState(rawValue: state),
              let certaintyValue = EffectCertainty(rawValue: certainty) else { throw invalid() }
        let issueValue: WidgetPublicIssue?
        if let issue {
            guard let decoded = WidgetPublicIssue(rawValue: issue) else { throw invalid() }
            issueValue = decoded
        } else {
            issueValue = nil
        }
        let reconstructedReceipt = try commitReceipt?.reconstruct()
        if stateValue == .succeeded {
            guard certaintyValue == .confirmed,
                  let reconstructedReceipt,
                  committedAt == reconstructedReceipt.committedAt,
                  issueValue == nil else { throw invalid() }
        } else {
            guard reconstructedReceipt == nil, committedAt == nil else { throw invalid() }
        }
        return try WidgetOperationSummary(
            identity: identity,
            kind: kindValue,
            state: stateValue,
            certainty: certaintyValue,
            scope: scope,
            scopeGeneration: scopeGeneration,
            generations: generations,
            commitReceipt: reconstructedReceipt,
            issue: issueValue
        )
    }

    private func invalid() -> Failure { PrivateStoreFailure.make(.integrityFailure) }
}

private struct PrivateWidgetRefreshPayload: Codable, Sendable {
    let schedulingState: String
    let nextScheduledAt: Date?
    let lastOperation: PrivateWidgetOperationPayload?

    init(_ value: WidgetRefreshSummary) throws {
        schedulingState = value.schedulingState.rawValue; nextScheduledAt = value.nextScheduledAt
        lastOperation = try value.lastOperation.map(PrivateWidgetOperationPayload.init)
    }

    func reconstruct() throws -> WidgetRefreshSummary {
        guard let state = WidgetRefreshSchedulingState(rawValue: schedulingState) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try WidgetRefreshSummary(
            schedulingState: state,
            nextScheduledAt: nextScheduledAt,
            lastOperation: try lastOperation?.reconstruct()
        )
    }
}

private struct PrivateWidgetReloadPayload: Codable, Sendable {
    let requestID: RequestID
    let context: PrivateWidgetContextPayload
    let projectionIdentity: WidgetProjectionIdentity
    let reason: String
    let notBefore: Date
    let expiresAt: Date

    init(_ value: WidgetReloadIntent) {
        requestID = value.requestID; context = PrivateWidgetContextPayload(value.context)
        projectionIdentity = value.projectionIdentity; reason = value.reason.rawValue
        notBefore = value.notBefore; expiresAt = value.expiresAt
    }

    func reconstruct() throws -> WidgetReloadIntent {
        guard let reasonValue = WidgetReloadReason(rawValue: reason) else { throw PrivateStoreFailure.make(.integrityFailure) }
        return try WidgetReloadIntent(
            requestID: requestID,
            context: context.reconstruct(),
            projectionIdentity: projectionIdentity,
            reason: reasonValue,
            notBefore: notBefore,
            expiresAt: expiresAt
        )
    }
}

private struct PrivateWidgetContextPayload: Codable, Sendable {
    let scope: Scope
    let scopeGeneration: ScopeGeneration
    let generations: ContextGenerations

    init(_ value: WidgetProjectionContext) {
        scope = value.scope; scopeGeneration = value.scopeGeneration; generations = value.generations
    }

    func reconstruct() throws -> WidgetProjectionContext {
        try WidgetProjectionContext(scope: scope, scopeGeneration: scopeGeneration, generations: generations)
    }
}

private struct PrivateWidgetProjectionPayload: Codable, Sendable {
    let identity: WidgetProjectionIdentity
    let context: PrivateWidgetContextPayload
    let generatedAt: Date
    let expiresAt: Date
    let condition: String
    let applications: [PrivateWidgetApplicationPayload]
    let operations: [PrivateWidgetOperationPayload]
    let refresh: PrivateWidgetRefreshPayload
    let issues: [String]
    let supportedActions: [String]
    let reloadIntent: PrivateWidgetReloadPayload?

    init(_ value: WidgetProjection) throws {
        identity = value.identity; context = PrivateWidgetContextPayload(value.context)
        generatedAt = value.generatedAt; expiresAt = value.expiresAt; condition = value.condition.rawValue
        applications = value.applications.map(PrivateWidgetApplicationPayload.init)
        operations = try value.operations.map(PrivateWidgetOperationPayload.init); refresh = try PrivateWidgetRefreshPayload(value.refresh)
        issues = value.issues.map(\.rawValue).sorted(); supportedActions = value.supportedActions.map(\.rawValue).sorted()
        reloadIntent = value.reloadIntent.map(PrivateWidgetReloadPayload.init)
    }

    func reconstruct() throws -> WidgetProjection {
        guard let conditionValue = WidgetProjectionCondition(rawValue: condition) else { throw PrivateStoreFailure.make(.integrityFailure) }
        let issueValues = try issues.map { raw -> WidgetPublicIssue in
            guard let value = WidgetPublicIssue(rawValue: raw) else { throw PrivateStoreFailure.make(.integrityFailure) }
            return value
        }
        let actionValues = try supportedActions.map { raw -> WidgetActionKind in
            guard let value = WidgetActionKind(rawValue: raw) else { throw PrivateStoreFailure.make(.integrityFailure) }
            return value
        }
        guard Set(issueValues).count == issueValues.count, issueValues.map(\.rawValue).sorted() == issues,
              Set(actionValues).count == actionValues.count, actionValues.map(\.rawValue).sorted() == supportedActions else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try WidgetProjection(
            identity: identity,
            context: context.reconstruct(),
            generatedAt: generatedAt,
            expiresAt: expiresAt,
            condition: conditionValue,
            applications: try applications.map { try $0.reconstruct() },
            operations: try operations.map { try $0.reconstruct() },
            refresh: refresh.reconstruct(),
            issues: issueValues,
            supportedActions: Set(actionValues),
            reloadIntent: try reloadIntent?.reconstruct()
        )
    }
}

private struct PrivateIdentityLifecyclePayload: Codable, Sendable {
    private let payloadVersion: Int
    private let operation: OperationIdentity
    private let kind: String
    private let state: String
    private let subjectID: UUID
    private let identityID: IdentityID?
    private let identityRevision: UInt64?
    private let inventoryRevision: UInt64?
    private let scope: Scope
    private let generations: ContextGenerations
    private let keyReference: SecretRef?
    private let protectedFile: ProtectedFileReference?
    private let importBinding: IdentityImportStagingBinding?
    private let purpose: String?
    private let format: String?
    private let destination: String?
    private let recipientID: UUID?
    private let consentRequestID: UUID?
    private let leaseID: UUID?
    private let terminalReceiptID: UUID?
    private let transitionID: UUID
    private let transitionSequence: UInt64
    private let commitBatchID: UUID
    private let requestDigest: String
    private let committedStoreRevision: UInt64

    private enum Keys: String, CaseIterable {
        case payloadVersion, operation, kind, state, subjectID, identityID, identityRevision
        case inventoryRevision, scope, generations, keyReference, protectedFile, importBinding, purpose
        case format, destination, recipientID, consentRequestID, leaseID, terminalReceiptID
        case transitionID, transitionSequence, commitBatchID, requestDigest, committedStoreRevision
    }

    init(_ value: IdentityLifecycleRecord) {
        payloadVersion = 1
        operation = value.operation
        kind = value.kind.rawValue
        state = value.state.rawValue
        subjectID = value.subjectID
        identityID = value.identityID
        identityRevision = value.identityRevision
        inventoryRevision = value.inventoryRevision
        scope = value.scope
        generations = value.generations
        keyReference = value.keyReference
        protectedFile = value.protectedFile
        importBinding = value.importBinding
        purpose = value.purpose
        format = value.format
        destination = value.destination
        recipientID = value.recipientID
        consentRequestID = value.consentRequestID
        leaseID = value.leaseID
        terminalReceiptID = value.terminalReceiptID
        transitionID = value.transitionID
        transitionSequence = value.transitionSequence
        commitBatchID = value.commitBatchID
        requestDigest = value.requestDigest
        committedStoreRevision = value.committedStoreRevision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: [
                "payloadVersion", "operation", "kind", "state", "subjectID", "scope", "generations",
                "transitionID", "transitionSequence", "commitBatchID", "requestDigest", "committedStoreRevision"
            ],
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        payloadVersion = try container.decode(Int.self, forKey: PrivateStoreCodingKey("payloadVersion"))
        operation = try container.decode(OperationIdentity.self, forKey: PrivateStoreCodingKey("operation"))
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        state = try container.decode(String.self, forKey: PrivateStoreCodingKey("state"))
        subjectID = try container.decode(UUID.self, forKey: PrivateStoreCodingKey("subjectID"))
        identityID = try container.decodeIfPresent(IdentityID.self, forKey: PrivateStoreCodingKey("identityID"))
        identityRevision = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("identityRevision"))
        inventoryRevision = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("inventoryRevision"))
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        generations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("generations"))
        keyReference = try container.decodeIfPresent(SecretRef.self, forKey: PrivateStoreCodingKey("keyReference"))
        protectedFile = try container.decodeIfPresent(ProtectedFileReference.self, forKey: PrivateStoreCodingKey("protectedFile"))
        importBinding = try container.decodeIfPresent(IdentityImportStagingBinding.self, forKey: PrivateStoreCodingKey("importBinding"))
        purpose = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("purpose"))
        format = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("format"))
        destination = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("destination"))
        recipientID = try container.decodeIfPresent(UUID.self, forKey: PrivateStoreCodingKey("recipientID"))
        consentRequestID = try container.decodeIfPresent(UUID.self, forKey: PrivateStoreCodingKey("consentRequestID"))
        leaseID = try container.decodeIfPresent(UUID.self, forKey: PrivateStoreCodingKey("leaseID"))
        terminalReceiptID = try container.decodeIfPresent(UUID.self, forKey: PrivateStoreCodingKey("terminalReceiptID"))
        transitionID = try container.decode(UUID.self, forKey: PrivateStoreCodingKey("transitionID"))
        transitionSequence = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("transitionSequence"))
        commitBatchID = try container.decode(UUID.self, forKey: PrivateStoreCodingKey("commitBatchID"))
        requestDigest = try container.decode(String.self, forKey: PrivateStoreCodingKey("requestDigest"))
        committedStoreRevision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("committedStoreRevision"))
    }

    func reconstruct() throws -> IdentityLifecycleRecord {
        guard payloadVersion == 1,
              let kind = IdentityLifecycleKind(rawValue: kind),
              let state = IdentityLifecycleState(rawValue: state) else {
            throw PrivateStoreFailure.make(.unavailable, operation: operation, scope: scope)
        }
        return try IdentityLifecycleRecord(
            operation: operation,
            kind: kind,
            state: state,
            subjectID: subjectID,
            identityID: identityID,
            identityRevision: identityRevision,
            inventoryRevision: inventoryRevision,
            scope: scope,
            generations: generations,
            keyReference: keyReference,
            protectedFile: protectedFile,
            purpose: purpose,
            format: format,
            destination: destination,
            recipientID: recipientID,
            consentRequestID: consentRequestID,
            leaseID: leaseID,
            terminalReceiptID: terminalReceiptID,
            transitionID: transitionID,
            transitionSequence: transitionSequence,
            commitBatchID: commitBatchID,
            requestDigest: requestDigest,
            committedStoreRevision: committedStoreRevision,
            importBinding: importBinding
        )
    }
}

struct PrivateIdentityKeyBindingPayload: Codable, Sendable {
    private let payloadVersion: Int
    private let identity: PrivateIdentityReportPayload
    private let keyReference: SecretRef
    private let certificateMaterialReference: SecretRef?
    private let exportPolicy: IdentityKeyExportPolicy?

    private enum V1Keys: String, CaseIterable {
        case payloadVersion, identity, keyReference
    }
    private enum V2Keys: String, CaseIterable {
        case payloadVersion, identity, keyReference, certificateMaterialReference
    }
    private enum V3Keys: String, CaseIterable {
        case payloadVersion, identity, keyReference, certificateMaterialReference, exportPolicy
    }

    init(_ value: IdentityKeyBindingRecord) {
        payloadVersion = 3
        identity = PrivateIdentityReportPayload(value.identity)
        keyReference = value.keyReference
        certificateMaterialReference = value.certificateMaterialReference
        exportPolicy = value.exportPolicy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        payloadVersion = try container.decode(Int.self, forKey: PrivateStoreCodingKey("payloadVersion"))
        let expectedKeys: Set<String>
        switch payloadVersion {
        case 1: expectedKeys = Set(V1Keys.allCases.map(\.rawValue))
        case 2: expectedKeys = Set(V2Keys.allCases.map(\.rawValue))
        case 3: expectedKeys = Set(V3Keys.allCases.map(\.rawValue))
        default: throw PrivateStoreFailure.make(.unavailable)
        }
        try requireExactKeys(container, expected: expectedKeys, decoder: decoder)
        identity = try container.decode(PrivateIdentityReportPayload.self, forKey: PrivateStoreCodingKey("identity"))
        keyReference = try container.decode(SecretRef.self, forKey: PrivateStoreCodingKey("keyReference"))
        certificateMaterialReference = try container.decodeIfPresent(
            SecretRef.self, forKey: PrivateStoreCodingKey("certificateMaterialReference")
        )
        exportPolicy = try container.decodeIfPresent(IdentityKeyExportPolicy.self, forKey: PrivateStoreCodingKey("exportPolicy"))
    }

    func reconstruct() throws -> IdentityKeyBindingRecord {
        guard (1...3).contains(payloadVersion) else { throw PrivateStoreFailure.make(.unavailable) }
        return try IdentityKeyBindingRecord(
            identity: identity.reconstruct(),
            keyReference: keyReference,
            certificateMaterialReference: certificateMaterialReference,
            exportPolicy: exportPolicy
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(payloadVersion, forKey: PrivateStoreCodingKey("payloadVersion"))
        try container.encode(identity, forKey: PrivateStoreCodingKey("identity"))
        try container.encode(keyReference, forKey: PrivateStoreCodingKey("keyReference"))
        switch payloadVersion {
        case 1:
            // Preserve the exact historical key set so canonical decoding accepts old rows.
            break
        case 2, 3:
            try container.encode(certificateMaterialReference, forKey: PrivateStoreCodingKey("certificateMaterialReference"))
            if payloadVersion == 3 { try container.encode(exportPolicy, forKey: PrivateStoreCodingKey("exportPolicy")) }
        default:
            throw EncodingError.invalidValue(
                payloadVersion,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Unsupported identity key-binding payload version."
                )
            )
        }
    }
}

private struct PrivateIdentityReportPayload: Codable, Sendable {
    let identityID: IdentityID
    let signingKey: SigningIdentityKey
    let keyOwner: KeyOwnerScope
    let scope: Scope
    let generations: ContextGenerations
    let revision: UInt64
    let lifecycleStatus: String
    let keyAvailability: String
    let keyCorrespondence: String
    let certificate: PrivateCertificateMetadataPayload
    let profileMembership: PrivateIdentityMembershipPayload
    let observedAt: Date

    private enum Keys: String, CaseIterable {
        case identityID, signingKey, keyOwner, scope, generations, revision, lifecycleStatus
        case keyAvailability, keyCorrespondence, certificate, profileMembership, observedAt
    }

    init(_ value: IdentityReport) {
        identityID = value.identityID
        signingKey = value.signingKey
        keyOwner = value.keyOwner
        scope = value.scope
        generations = value.generations
        revision = value.revision.rawValue
        lifecycleStatus = value.lifecycleStatus.rawValue
        keyAvailability = value.keyAvailability.rawValue
        keyCorrespondence = value.keyCorrespondence.rawValue
        certificate = PrivateCertificateMetadataPayload(value.certificate)
        profileMembership = PrivateIdentityMembershipPayload(value.profileMembership)
        observedAt = value.observedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        identityID = try container.decode(IdentityID.self, forKey: PrivateStoreCodingKey("identityID"))
        signingKey = try container.decode(SigningIdentityKey.self, forKey: PrivateStoreCodingKey("signingKey"))
        keyOwner = try container.decode(KeyOwnerScope.self, forKey: PrivateStoreCodingKey("keyOwner"))
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        generations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("generations"))
        revision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("revision"))
        lifecycleStatus = try container.decode(String.self, forKey: PrivateStoreCodingKey("lifecycleStatus"))
        keyAvailability = try container.decode(String.self, forKey: PrivateStoreCodingKey("keyAvailability"))
        keyCorrespondence = try container.decode(String.self, forKey: PrivateStoreCodingKey("keyCorrespondence"))
        certificate = try container.decode(PrivateCertificateMetadataPayload.self, forKey: PrivateStoreCodingKey("certificate"))
        profileMembership = try container.decode(PrivateIdentityMembershipPayload.self, forKey: PrivateStoreCodingKey("profileMembership"))
        observedAt = try container.decode(Date.self, forKey: PrivateStoreCodingKey("observedAt"))
    }

    func reconstruct() throws -> IdentityReport {
        guard let lifecycle = IdentityLifecycleStatus(rawValue: lifecycleStatus),
              let availability = IdentityKeyAvailability(rawValue: keyAvailability),
              let correspondence = IdentityKeyCorrespondence(rawValue: keyCorrespondence) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try IdentityReport(
            identityID: identityID,
            signingKey: signingKey,
            keyOwner: keyOwner,
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: revision),
            lifecycleStatus: lifecycle,
            keyAvailability: availability,
            keyCorrespondence: correspondence,
            certificate: certificate.reconstruct(),
            profileMembership: profileMembership.reconstruct(),
            observedAt: observedAt
        )
    }
}

private struct PrivateCertificateMetadataPayload: Codable, Sendable {
    let certificateID: CertificateID
    let publicKeyFingerprint: PublicKeyFingerprint
    let subject: String?
    let issuer: String?
    let teamClaim: AccountTeamKey?
    let remoteCertificateID: AppleResourceID?
    let notBefore: Date
    let notAfter: Date
    let issuerTrust: String
    let revocationStatus: String
    let revocationEvidenceLevel: EvidenceLevel?
    let revocationObservedAt: Date?

    private enum Keys: String, CaseIterable {
        case certificateID, publicKeyFingerprint, subject, issuer, teamClaim, remoteCertificateID
        case notBefore, notAfter, issuerTrust, revocationStatus, revocationEvidenceLevel, revocationObservedAt
    }

    init(_ value: CertificateMetadata) {
        certificateID = value.certificateID
        publicKeyFingerprint = value.publicKeyFingerprint
        subject = value.subject?.rawValue
        issuer = value.issuer?.rawValue
        teamClaim = value.teamClaim
        remoteCertificateID = value.remoteCertificateID
        notBefore = value.validity.notBefore
        notAfter = value.validity.notAfter
        issuerTrust = value.issuerTrust.rawValue
        revocationStatus = value.revocation.status.rawValue
        revocationEvidenceLevel = value.revocation.evidenceLevel
        revocationObservedAt = value.revocation.observedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting([
                "subject", "issuer", "teamClaim", "remoteCertificateID",
                "revocationEvidenceLevel", "revocationObservedAt"
            ]),
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        certificateID = try container.decode(CertificateID.self, forKey: PrivateStoreCodingKey("certificateID"))
        publicKeyFingerprint = try container.decode(PublicKeyFingerprint.self, forKey: PrivateStoreCodingKey("publicKeyFingerprint"))
        subject = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("subject"))
        issuer = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("issuer"))
        teamClaim = try container.decodeIfPresent(AccountTeamKey.self, forKey: PrivateStoreCodingKey("teamClaim"))
        remoteCertificateID = try container.decodeIfPresent(AppleResourceID.self, forKey: PrivateStoreCodingKey("remoteCertificateID"))
        notBefore = try container.decode(Date.self, forKey: PrivateStoreCodingKey("notBefore"))
        notAfter = try container.decode(Date.self, forKey: PrivateStoreCodingKey("notAfter"))
        issuerTrust = try container.decode(String.self, forKey: PrivateStoreCodingKey("issuerTrust"))
        revocationStatus = try container.decode(String.self, forKey: PrivateStoreCodingKey("revocationStatus"))
        revocationEvidenceLevel = try container.decodeIfPresent(EvidenceLevel.self, forKey: PrivateStoreCodingKey("revocationEvidenceLevel"))
        revocationObservedAt = try container.decodeIfPresent(Date.self, forKey: PrivateStoreCodingKey("revocationObservedAt"))
    }

    func reconstruct() throws -> CertificateMetadata {
        guard let trust = IdentityIssuerTrust(rawValue: issuerTrust),
              let status = CertificateRevocationStatus(rawValue: revocationStatus) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: publicKeyFingerprint,
            subject: try subject.map { try CertificateDistinguishedName(rawValue: $0) },
            issuer: try issuer.map { try CertificateDistinguishedName(rawValue: $0) },
            teamClaim: teamClaim,
            remoteCertificateID: remoteCertificateID,
            validity: CertificateValidity(notBefore: notBefore, notAfter: notAfter),
            issuerTrust: trust,
            revocation: CertificateRevocationEvidence(
                status: status,
                evidenceLevel: revocationEvidenceLevel,
                observedAt: revocationObservedAt
            )
        )
    }
}

private struct PrivateIdentityMembershipPayload: Codable, Sendable {
    let status: String
    let profileIDs: [ProfileID]

    private enum Keys: String, CaseIterable { case status, profileIDs }

    init(_ value: IdentityProfileMembership) {
        status = value.status.rawValue
        profileIDs = value.profileIDs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        status = try container.decode(String.self, forKey: PrivateStoreCodingKey("status"))
        profileIDs = try container.decode([ProfileID].self, forKey: PrivateStoreCodingKey("profileIDs"))
    }

    func reconstruct() throws -> IdentityProfileMembership {
        guard let value = ProfileMembershipStatus(rawValue: status) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try IdentityProfileMembership(status: value, profileIDs: profileIDs)
    }
}

private struct PrivatePairingPeerPayload: Codable, Sendable {
    let deviceID: DeviceID
    let protocolKind: String
    let liveIdentifier: String
    let publicKeyFingerprint: PublicKeyFingerprint

    init(_ value: PairingPeerBinding) {
        deviceID = value.deviceID
        protocolKind = value.protocolKind.rawValue
        liveIdentifier = value.liveIdentifier.rawValue
        publicKeyFingerprint = value.publicKeyFingerprint
    }

    func reconstruct() throws -> PairingPeerBinding {
        guard let pairingProtocol = PairingProtocol(rawValue: protocolKind) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return PairingPeerBinding(
            deviceID: deviceID,
            protocolKind: pairingProtocol,
            liveIdentifier: try DevicePeerIdentifier(liveIdentifier),
            publicKeyFingerprint: publicKeyFingerprint
        )
    }
}

private struct PrivatePairingRecordPayload: Codable, Sendable {
    let identity: PairingRecordIdentity
    let peer: PrivatePairingPeerPayload
    let revision: UInt64
    let formatVersion: UInt16
    let credential: SecretRef
    let scope: Scope
    let generations: ContextGenerations
    let status: String

    private enum Keys: String, CaseIterable { case identity, peer, revision, formatVersion, credential, scope, generations, status }

    init(_ value: PairingRecordRef) {
        identity = value.identity
        peer = PrivatePairingPeerPayload(value.peer)
        revision = value.revision
        formatVersion = value.formatVersion
        credential = value.credential
        scope = value.scope
        generations = value.generations
        status = value.status.rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        identity = try container.decode(PairingRecordIdentity.self, forKey: PrivateStoreCodingKey("identity"))
        peer = try container.decode(PrivatePairingPeerPayload.self, forKey: PrivateStoreCodingKey("peer"))
        revision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("revision"))
        formatVersion = try container.decode(UInt16.self, forKey: PrivateStoreCodingKey("formatVersion"))
        credential = try container.decode(SecretRef.self, forKey: PrivateStoreCodingKey("credential"))
        scope = try container.decode(Scope.self, forKey: PrivateStoreCodingKey("scope"))
        generations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("generations"))
        status = try container.decode(String.self, forKey: PrivateStoreCodingKey("status"))
    }

    func reconstruct() throws -> PairingRecordRef {
        guard let recordStatus = PairingRecordStatus(rawValue: status) else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try PairingRecordRef(
            identity: identity,
            peer: peer.reconstruct(),
            revision: revision,
            formatVersion: formatVersion,
            credential: credential,
            scope: scope,
            generations: generations,
            status: recordStatus
        )
    }
}

private struct PrivateDeviceIdentityPayload: Codable, Sendable {
    let peer: PrivatePairingPeerPayload
    let model: String?
    let productType: String?
    let operatingSystemBuild: String
    let evidence: RedactedEvidence

    private enum Keys: String, CaseIterable { case peer, model, productType, operatingSystemBuild, evidence }

    init(_ value: DeviceIdentitySnapshot) {
        peer = PrivatePairingPeerPayload(value.peer)
        model = value.model
        productType = value.productType
        operatingSystemBuild = value.operatingSystemBuild
        evidence = value.evidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireKeySet(
            container,
            required: Set(Keys.allCases.map(\.rawValue)).subtracting(["model", "productType"]),
            allowed: Set(Keys.allCases.map(\.rawValue)),
            decoder: decoder
        )
        peer = try container.decode(PrivatePairingPeerPayload.self, forKey: PrivateStoreCodingKey("peer"))
        model = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("model"))
        productType = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("productType"))
        operatingSystemBuild = try container.decode(String.self, forKey: PrivateStoreCodingKey("operatingSystemBuild"))
        evidence = try container.decode(RedactedEvidence.self, forKey: PrivateStoreCodingKey("evidence"))
    }

    func reconstruct() throws -> DeviceIdentitySnapshot {
        try DeviceIdentitySnapshot(
            peer: peer.reconstruct(),
            model: model,
            productType: productType,
            operatingSystemBuild: operatingSystemBuild,
            evidence: evidence
        )
    }
}

private struct PrivateOwnerRecordEnvelope: Codable, Sendable {
    let formatIdentifier: String
    let formatVersion: Int64
    let recordTypeCode: Int16
    let payload: Data

    private enum Keys: String, CaseIterable { case formatIdentifier, formatVersion, recordTypeCode, payload }

    init(formatIdentifier: String, formatVersion: Int64, recordTypeCode: Int16, payload: Data) {
        self.formatIdentifier = formatIdentifier
        self.formatVersion = formatVersion
        self.recordTypeCode = recordTypeCode
        self.payload = payload
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == Set(Keys.allCases.map(\.rawValue)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid owner-record envelope shape."))
        }
        formatIdentifier = try container.decode(String.self, forKey: PrivateStoreCodingKey("formatIdentifier"))
        formatVersion = try container.decode(Int64.self, forKey: PrivateStoreCodingKey("formatVersion"))
        recordTypeCode = try container.decode(Int16.self, forKey: PrivateStoreCodingKey("recordTypeCode"))
        payload = try container.decode(Data.self, forKey: PrivateStoreCodingKey("payload"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(formatIdentifier, forKey: PrivateStoreCodingKey("formatIdentifier"))
        try container.encode(formatVersion, forKey: PrivateStoreCodingKey("formatVersion"))
        try container.encode(recordTypeCode, forKey: PrivateStoreCodingKey("recordTypeCode"))
        try container.encode(payload, forKey: PrivateStoreCodingKey("payload"))
    }
}

private func requireExactKeys(
    _ container: KeyedDecodingContainer<PrivateStoreCodingKey>,
    expected: Set<String>,
    decoder: Decoder
) throws {
    guard Set(container.allKeys.map(\.stringValue)) == expected else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "A private owner-record value has an unsupported shape."
        ))
    }
}

private func requireKeySet(
    _ container: KeyedDecodingContainer<PrivateStoreCodingKey>,
    required: Set<String>,
    allowed: Set<String>,
    decoder: Decoder
) throws {
    let keys = Set(container.allKeys.map(\.stringValue))
    guard required.isSubset(of: keys), keys.isSubset(of: allowed) else {
        throw DecodingError.dataCorrupted(.init(
            codingPath: decoder.codingPath,
            debugDescription: "A private owner-record value has an unsupported shape."
        ))
    }
}

private struct PrivateAccountReferencePayload: Codable, Sendable {
    let accountID: AccountID
    let revision: AccountRecordRevision
    let generation: AccountGeneration

    init(_ value: AccountReference) {
        accountID = value.accountID
        revision = value.revision
        generation = value.generation
    }

    var value: AccountReference { AccountReference(accountID: accountID, revision: revision, generation: generation) }
}

private struct PrivateTeamMembershipReferencePayload: Codable, Sendable {
    let membershipID: TeamMembershipID
    let accountTeam: AccountTeamKey
    let revision: TeamMembershipRevision

    init(_ value: TeamMembershipReference) {
        membershipID = value.membershipID
        accountTeam = value.accountTeam
        revision = value.revision
    }

    var value: TeamMembershipReference {
        TeamMembershipReference(membershipID: membershipID, accountTeam: accountTeam, revision: revision)
    }
}

private struct PrivateAppleIdentityPayload: Codable, Sendable {
    let realmID: String
    let dsid: String

    init(_ value: VerifiedAppleAccountIdentity) {
        realmID = value.claim.realmID.rawValue
        dsid = value.claim.dsid.rawValue
    }

    var value: VerifiedAppleAccountIdentity {
        get throws {
            VerifiedAppleAccountIdentity(claim: try AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: realmID),
                dsid: AppleDSID(rawValue: dsid)
            ))
        }
    }
}

private struct PrivateAccountRecordPayload: Codable, Sendable {
    let reference: PrivateAccountReferencePayload
    let installationID: InstallationID
    let emailLocator: String
    let displayName: String?
    let verifiedIdentity: PrivateAppleIdentityPayload?
    let status: String
    let selectedMembership: PrivateTeamMembershipReferencePayload?
    let credentialReference: SecretRef?

    init(_ value: AccountRecord) {
        reference = PrivateAccountReferencePayload(value.reference)
        installationID = value.installationID
        emailLocator = value.emailLocator.rawValue
        displayName = value.displayName
        verifiedIdentity = value.verifiedIdentity.map(PrivateAppleIdentityPayload.init)
        status = value.status.rawValue
        selectedMembership = value.selectedMembership.map(PrivateTeamMembershipReferencePayload.init)
        credentialReference = value.credentialReference
    }

    var value: AccountRecord {
        get throws {
            guard let lifecycle = AccountLifecycleStatus(rawValue: status) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return try AccountRecord(
                reference: reference.value,
                installationID: installationID,
                emailLocator: AccountEmailLocator(rawValue: emailLocator),
                displayName: displayName,
                verifiedIdentity: try verifiedIdentity?.value,
                status: lifecycle,
                selectedMembership: selectedMembership?.value,
                credentialReference: credentialReference
            )
        }
    }

    private enum Keys: String, CaseIterable {
        case reference, installationID, emailLocator, displayName, verifiedIdentity, status, selectedMembership, credentialReference
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        reference = try container.decode(PrivateAccountReferencePayload.self, forKey: PrivateStoreCodingKey("reference"))
        installationID = try container.decode(InstallationID.self, forKey: PrivateStoreCodingKey("installationID"))
        emailLocator = try container.decode(String.self, forKey: PrivateStoreCodingKey("emailLocator"))
        displayName = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("displayName"))
        verifiedIdentity = try container.decodeIfPresent(PrivateAppleIdentityPayload.self, forKey: PrivateStoreCodingKey("verifiedIdentity"))
        status = try container.decode(String.self, forKey: PrivateStoreCodingKey("status"))
        selectedMembership = try container.decodeIfPresent(PrivateTeamMembershipReferencePayload.self, forKey: PrivateStoreCodingKey("selectedMembership"))
        credentialReference = try container.decodeIfPresent(SecretRef.self, forKey: PrivateStoreCodingKey("credentialReference"))
        _ = try value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(reference, forKey: PrivateStoreCodingKey("reference"))
        try container.encode(installationID, forKey: PrivateStoreCodingKey("installationID"))
        try container.encode(emailLocator, forKey: PrivateStoreCodingKey("emailLocator"))
        try container.encode(displayName, forKey: PrivateStoreCodingKey("displayName"))
        try container.encode(verifiedIdentity, forKey: PrivateStoreCodingKey("verifiedIdentity"))
        try container.encode(status, forKey: PrivateStoreCodingKey("status"))
        try container.encode(selectedMembership, forKey: PrivateStoreCodingKey("selectedMembership"))
        try container.encode(credentialReference, forKey: PrivateStoreCodingKey("credentialReference"))
    }
}

private struct PrivateTeamPermissionPayload: Codable, Sendable {
    let code: String
    let granted: Bool
    let evidenceLevel: EvidenceLevel
    let observedAtBits: UInt64

    init(_ value: TeamPermissionEvidence) {
        code = value.code.rawValue
        granted = value.granted
        evidenceLevel = value.evidenceLevel
        observedAtBits = value.observedAt.timeIntervalSinceReferenceDate.bitPattern
    }

    var value: TeamPermissionEvidence {
        get throws {
            try TeamPermissionEvidence(
                code: TeamPermissionCode(rawValue: code),
                granted: granted,
                evidenceLevel: evidenceLevel,
                observedAt: Date(timeIntervalSinceReferenceDate: Double(bitPattern: observedAtBits))
            )
        }
    }

    private enum Keys: String, CaseIterable { case code, granted, evidenceLevel, observedAtBits }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        code = try container.decode(String.self, forKey: PrivateStoreCodingKey("code"))
        granted = try container.decode(Bool.self, forKey: PrivateStoreCodingKey("granted"))
        evidenceLevel = try container.decode(EvidenceLevel.self, forKey: PrivateStoreCodingKey("evidenceLevel"))
        observedAtBits = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("observedAtBits"))
        _ = try value
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(code, forKey: PrivateStoreCodingKey("code"))
        try container.encode(granted, forKey: PrivateStoreCodingKey("granted"))
        try container.encode(evidenceLevel, forKey: PrivateStoreCodingKey("evidenceLevel"))
        try container.encode(observedAtBits, forKey: PrivateStoreCodingKey("observedAtBits"))
    }
}

private struct PrivateTeamQuotaPayload: Codable, Sendable {
    let code: String
    let observedValue: UInt64?
    let limit: UInt64?
    let evidenceLevel: EvidenceLevel
    let observedAtBits: UInt64

    init(_ value: TeamQuotaEvidence) {
        code = value.code.rawValue
        observedValue = value.observedValue
        limit = value.limit
        evidenceLevel = value.evidenceLevel
        observedAtBits = value.observedAt.timeIntervalSinceReferenceDate.bitPattern
    }

    var value: TeamQuotaEvidence {
        get throws {
            try TeamQuotaEvidence(
                code: TeamQuotaCode(rawValue: code),
                observedValue: observedValue,
                limit: limit,
                evidenceLevel: evidenceLevel,
                observedAt: Date(timeIntervalSinceReferenceDate: Double(bitPattern: observedAtBits))
            )
        }
    }

    private enum Keys: String, CaseIterable { case code, observedValue, limit, evidenceLevel, observedAtBits }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        code = try container.decode(String.self, forKey: PrivateStoreCodingKey("code"))
        observedValue = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("observedValue"))
        limit = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("limit"))
        evidenceLevel = try container.decode(EvidenceLevel.self, forKey: PrivateStoreCodingKey("evidenceLevel"))
        observedAtBits = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("observedAtBits"))
        _ = try value
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(code, forKey: PrivateStoreCodingKey("code"))
        try container.encode(observedValue, forKey: PrivateStoreCodingKey("observedValue"))
        try container.encode(limit, forKey: PrivateStoreCodingKey("limit"))
        try container.encode(evidenceLevel, forKey: PrivateStoreCodingKey("evidenceLevel"))
        try container.encode(observedAtBits, forKey: PrivateStoreCodingKey("observedAtBits"))
    }
}

private struct PrivateTeamMembershipPayload: Codable, Sendable {
    let reference: PrivateTeamMembershipReferencePayload
    let displayName: String
    let kind: String
    let program: String
    let permissions: [PrivateTeamPermissionPayload]
    let quotas: [PrivateTeamQuotaPayload]
    let fetchedAtBits: UInt64

    init(_ value: TeamMembershipSnapshot) {
        reference = PrivateTeamMembershipReferencePayload(value.reference)
        displayName = value.displayName
        kind = value.kind.rawValue
        program = value.program.rawValue
        permissions = value.permissionEvidence
            .sorted { $0.code.rawValue < $1.code.rawValue }
            .map(PrivateTeamPermissionPayload.init)
        quotas = value.quotaEvidence
            .sorted { $0.code.rawValue < $1.code.rawValue }
            .map(PrivateTeamQuotaPayload.init)
        fetchedAtBits = value.fetchedAt.timeIntervalSinceReferenceDate.bitPattern
    }

    var value: TeamMembershipSnapshot {
        get throws {
            guard let decodedKind = AppleTeamKind(rawValue: kind),
                  let decodedProgram = AppleDeveloperProgram(rawValue: program) else {
                throw PrivateStoreFailure.make(.integrityFailure)
            }
            return try TeamMembershipSnapshot(
                reference: reference.value,
                displayName: displayName,
                kind: decodedKind,
                program: decodedProgram,
                permissionEvidence: Set(try permissions.map { try $0.value }),
                quotaEvidence: Set(try quotas.map { try $0.value }),
                fetchedAt: Date(timeIntervalSinceReferenceDate: Double(bitPattern: fetchedAtBits))
            )
        }
    }

    private enum Keys: String, CaseIterable { case reference, displayName, kind, program, permissions, quotas, fetchedAtBits }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        reference = try container.decode(PrivateTeamMembershipReferencePayload.self, forKey: PrivateStoreCodingKey("reference"))
        displayName = try container.decode(String.self, forKey: PrivateStoreCodingKey("displayName"))
        kind = try container.decode(String.self, forKey: PrivateStoreCodingKey("kind"))
        program = try container.decode(String.self, forKey: PrivateStoreCodingKey("program"))
        permissions = try container.decode([PrivateTeamPermissionPayload].self, forKey: PrivateStoreCodingKey("permissions"))
        quotas = try container.decode([PrivateTeamQuotaPayload].self, forKey: PrivateStoreCodingKey("quotas"))
        fetchedAtBits = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("fetchedAtBits"))
        _ = try value
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(reference, forKey: PrivateStoreCodingKey("reference"))
        try container.encode(displayName, forKey: PrivateStoreCodingKey("displayName"))
        try container.encode(kind, forKey: PrivateStoreCodingKey("kind"))
        try container.encode(program, forKey: PrivateStoreCodingKey("program"))
        try container.encode(permissions, forKey: PrivateStoreCodingKey("permissions"))
        try container.encode(quotas, forKey: PrivateStoreCodingKey("quotas"))
        try container.encode(fetchedAtBits, forKey: PrivateStoreCodingKey("fetchedAtBits"))
    }
}

private struct PrivateProviderPolicyReferencePayload: Codable, Sendable {
    let providerID: String
    let revision: ProviderConfigurationRevision
    init(_ value: ProviderPolicyReference) { providerID = value.providerID.rawValue; revision = value.revision }
    var value: ProviderPolicyReference { get throws { try ProviderPolicyReference(providerID: ProviderID(rawValue: providerID), revision: revision) } }
}

private struct PrivateSessionReferencePayload: Codable, Sendable {
    let sessionID: SessionID
    let accountID: AccountID
    let accountGeneration: AccountGeneration
    let sessionGeneration: SessionGeneration
    let providerPolicy: PrivateProviderPolicyReferencePayload
    init(_ value: SessionReference) {
        sessionID = value.sessionID
        accountID = value.accountID
        accountGeneration = value.accountGeneration
        sessionGeneration = value.sessionGeneration
        providerPolicy = PrivateProviderPolicyReferencePayload(value.providerPolicy)
    }
    var value: SessionReference {
        get throws {
            SessionReference(
                sessionID: sessionID,
                accountID: accountID,
                accountGeneration: accountGeneration,
                sessionGeneration: sessionGeneration,
                providerPolicy: try providerPolicy.value
            )
        }
    }
}

private struct PrivateAuthenticationSessionPayload: Codable, Sendable {
    let reference: PrivateSessionReferencePayload
    let verifiedIdentity: PrivateAppleIdentityPayload
    let credentialReference: SecretRef
    let installationID: InstallationID
    let acquiredAtBits: UInt64
    let lastAcceptedAtBits: UInt64?
    let expiryDateBits: UInt64?
    let expiryUnknown: Bool

    init(_ value: AuthenticationSessionRecord) {
        reference = PrivateSessionReferencePayload(value.reference)
        verifiedIdentity = PrivateAppleIdentityPayload(value.verifiedIdentity)
        credentialReference = value.credentialReference
        installationID = value.credentialReference.scope.installationID
        acquiredAtBits = value.acquiredAt.timeIntervalSinceReferenceDate.bitPattern
        lastAcceptedAtBits = value.lastAcceptedAt.map { $0.timeIntervalSinceReferenceDate.bitPattern }
        switch value.expiryEvidence {
        case .known(let date): expiryDateBits = date.timeIntervalSinceReferenceDate.bitPattern; expiryUnknown = false
        case .unknown: expiryDateBits = nil; expiryUnknown = true
        }
    }

    var value: AuthenticationSessionRecord {
        get throws {
            let expiry: SessionExpiryEvidence
            if expiryUnknown {
                guard expiryDateBits == nil else { throw PrivateStoreFailure.make(.integrityFailure) }
                expiry = .unknown
            } else {
                guard let expiryDateBits else { throw PrivateStoreFailure.make(.integrityFailure) }
                expiry = .known(Date(timeIntervalSinceReferenceDate: Double(bitPattern: expiryDateBits)))
            }
            return try AuthenticationSessionRecord(
                reference: reference.value,
                verifiedIdentity: verifiedIdentity.value,
                credentialReference: credentialReference,
                installationID: installationID,
                acquiredAt: Date(timeIntervalSinceReferenceDate: Double(bitPattern: acquiredAtBits)),
                lastAcceptedAt: lastAcceptedAtBits.map { Date(timeIntervalSinceReferenceDate: Double(bitPattern: $0)) },
                expiryEvidence: expiry
            )
        }
    }

    private enum Keys: String, CaseIterable { case reference, verifiedIdentity, credentialReference, installationID, acquiredAtBits, lastAcceptedAtBits, expiryDateBits, expiryUnknown }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        try requireExactKeys(container, expected: Set(Keys.allCases.map(\.rawValue)), decoder: decoder)
        reference = try container.decode(PrivateSessionReferencePayload.self, forKey: PrivateStoreCodingKey("reference"))
        verifiedIdentity = try container.decode(PrivateAppleIdentityPayload.self, forKey: PrivateStoreCodingKey("verifiedIdentity"))
        credentialReference = try container.decode(SecretRef.self, forKey: PrivateStoreCodingKey("credentialReference"))
        installationID = try container.decode(InstallationID.self, forKey: PrivateStoreCodingKey("installationID"))
        acquiredAtBits = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("acquiredAtBits"))
        lastAcceptedAtBits = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("lastAcceptedAtBits"))
        expiryDateBits = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("expiryDateBits"))
        expiryUnknown = try container.decode(Bool.self, forKey: PrivateStoreCodingKey("expiryUnknown"))
        _ = try value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(reference, forKey: PrivateStoreCodingKey("reference"))
        try container.encode(verifiedIdentity, forKey: PrivateStoreCodingKey("verifiedIdentity"))
        try container.encode(credentialReference, forKey: PrivateStoreCodingKey("credentialReference"))
        try container.encode(installationID, forKey: PrivateStoreCodingKey("installationID"))
        try container.encode(acquiredAtBits, forKey: PrivateStoreCodingKey("acquiredAtBits"))
        try container.encode(lastAcceptedAtBits, forKey: PrivateStoreCodingKey("lastAcceptedAtBits"))
        try container.encode(expiryDateBits, forKey: PrivateStoreCodingKey("expiryDateBits"))
        try container.encode(expiryUnknown, forKey: PrivateStoreCodingKey("expiryUnknown"))
    }
}

/// Private codec projection for Settings. It uses SettingValue's typed public accessors and
/// validated constructors; the Domain value remains non-Codable and its storage stays private.
private struct PrivateProviderRegistryEntryPayload: Codable, Sendable {
    let id: UUID
    let name: String
    let endpoint: String
    let isHidden: Bool

    init(_ entry: ProviderRegistryEntry) {
        id = entry.id
        name = entry.name
        endpoint = entry.endpoint.canonicalASCII
        isHidden = entry.isHidden
    }

    func reconstruct() throws -> ProviderRegistryEntry {
        let endpoint = try ProviderRegistryEndpoint(endpoint)
        guard endpoint.canonicalASCII == self.endpoint else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try ProviderRegistryEntry(id: id, name: name, endpoint: endpoint, isHidden: isHidden)
    }
}

/// Type 20 is a separately versioned companion payload. Its envelope remains owner-codec V1;
/// keeping the scalar snapshot codec unchanged preserves existing CFG-v1 bytes.
private struct PrivateProviderRegistryPayload: Codable, Sendable {
    let schemaVersion: UInt32
    let snapshotID: ConfigSnapshotID
    let entries: [PrivateProviderRegistryEntryPayload]

    init(snapshotID: ConfigSnapshotID, registry: ProviderRegistrySnapshot) {
        schemaVersion = 1
        self.snapshotID = snapshotID
        entries = registry.entries.map(PrivateProviderRegistryEntryPayload.init)
    }

    var value: ProviderRegistrySnapshot {
        get throws {
            guard schemaVersion == 1, snapshotID.scope.accountID == nil,
                  snapshotID.scope.teamID == nil, snapshotID.scope.deviceID == nil,
                  snapshotID.scope.appID == nil, snapshotID.scope.sourceID == nil,
                  entries.count <= ProviderRegistrySnapshot.maximumEntries else {
                throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
            }
            return try ProviderRegistrySnapshot(entries: entries.map { try $0.reconstruct() })
        }
    }

    private enum Keys: String, CaseIterable { case schemaVersion, snapshotID, entries }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == Set(Keys.allCases.map(\.rawValue)) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid provider registry companion shape."
            ))
        }
        schemaVersion = try container.decode(UInt32.self, forKey: PrivateStoreCodingKey("schemaVersion"))
        snapshotID = try container.decode(ConfigSnapshotID.self, forKey: PrivateStoreCodingKey("snapshotID"))
        entries = try container.decode([PrivateProviderRegistryEntryPayload].self, forKey: PrivateStoreCodingKey("entries"))
        guard schemaVersion == 1, entries.count <= ProviderRegistrySnapshot.maximumEntries else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Unsupported provider registry companion version or size."
            ))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(schemaVersion, forKey: PrivateStoreCodingKey("schemaVersion"))
        try container.encode(snapshotID, forKey: PrivateStoreCodingKey("snapshotID"))
        try container.encode(entries, forKey: PrivateStoreCodingKey("entries"))
    }
}

private struct PrivateM17DatabaseMaintenancePayload: Codable, Sendable {
    let installationID: InstallationID
    let schemaVersion: UInt32
    let ownerRevision: UInt64
    let recreateDatabaseOnNextStart: Bool?

    init(_ state: M17DatabaseMaintenanceState) {
        installationID = state.scope.installationID
        schemaVersion = state.schemaVersion
        ownerRevision = state.ownerRevision.rawValue
        recreateDatabaseOnNextStart = state.recreateDatabaseOnNextStart
    }

    func reconstruct() throws -> M17DatabaseMaintenanceState {
        guard schemaVersion == M17DatabaseMaintenanceState.schemaVersion else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return try M17DatabaseMaintenanceState(
            scope: Scope(installationID: installationID),
            schemaVersion: schemaVersion,
            ownerRevision: M17OwnerStateRevision(rawValue: ownerRevision),
            recreateDatabaseOnNextStart: recreateDatabaseOnNextStart
        )
    }

    private enum Keys: String, CaseIterable { case installationID, schemaVersion, ownerRevision, recreateDatabaseOnNextStart }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let requestKey = PrivateStoreCodingKey("recreateDatabaseOnNextStart")
        var expected = Set(Keys.allCases.map(\.rawValue))
        if !container.contains(requestKey) {
            expected.remove(requestKey.stringValue)
        }
        guard Set(container.allKeys.map(\.stringValue)) == expected else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid M17 maintenance payload shape."
            ))
        }
        installationID = try container.decode(InstallationID.self, forKey: PrivateStoreCodingKey("installationID"))
        schemaVersion = try container.decode(UInt32.self, forKey: PrivateStoreCodingKey("schemaVersion"))
        ownerRevision = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("ownerRevision"))
        recreateDatabaseOnNextStart = try container.decodeIfPresent(Bool.self, forKey: requestKey)
        guard schemaVersion == M17DatabaseMaintenanceState.schemaVersion, ownerRevision > 0 else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Unsupported M17 owner state version or revision."
            ))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(installationID, forKey: PrivateStoreCodingKey("installationID"))
        try container.encode(schemaVersion, forKey: PrivateStoreCodingKey("schemaVersion"))
        try container.encode(ownerRevision, forKey: PrivateStoreCodingKey("ownerRevision"))
        try container.encodeIfPresent(recreateDatabaseOnNextStart, forKey: PrivateStoreCodingKey("recreateDatabaseOnNextStart"))
    }
}

private struct PrivateConfigSnapshotPayload: Codable, Sendable {
    private static let currentPayloadVersion: UInt32 = 2
    let payloadVersion: UInt32
    let id: ConfigSnapshotID
    let scope: SettingScope
    let settings: [PrivateConfigurationSettingPayload]
    let compatibilityEntries: [PrivateConfigurationCompatibilityPayload]
    let applicationLaunchState: M01LaunchState?
    /// Absent on legacy rows. Those settings remain readable but cannot prove an exact retry.
    let requestDigest: String?

    init(_ snapshot: ConfigSnapshot, requestDigest: String? = nil) {
        payloadVersion = Self.currentPayloadVersion
        id = snapshot.id
        scope = snapshot.scope
        settings = snapshot.settings.map(PrivateConfigurationSettingPayload.init)
        compatibilityEntries = snapshot.compatibilityEntries.map(PrivateConfigurationCompatibilityPayload.init)
        applicationLaunchState = snapshot.applicationLaunchState
        self.requestDigest = requestDigest
    }

    var value: ConfigSnapshot {
        get throws {
            let decodedSettings = try settings.map { try $0.value }
            let decodedCompatibility = try compatibilityEntries.map { try $0.value }
            return try ConfigSnapshot(
                id: ConfigSnapshotID(scope: id.scope, schemaVersion: id.schemaVersion, revision: id.revision),
                scope: scope,
                settings: decodedSettings,
                compatibilityEntries: decodedCompatibility,
                applicationLaunchState: applicationLaunchState
            )
        }
    }

    private enum Keys: String, CaseIterable { case id, scope, settings, compatibilityEntries }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let payloadVersionKey = PrivateStoreCodingKey("payloadVersion")
        let launchStateKey = PrivateStoreCodingKey("applicationLaunchState")
        let version: UInt32 = container.contains(payloadVersionKey)
            ? try container.decode(UInt32.self, forKey: payloadVersionKey)
            : 1
        guard version == 1 || version == Self.currentPayloadVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: payloadVersionKey,
                in: container,
                debugDescription: "Unsupported configuration snapshot payload version."
            )
        }
        if version == Self.currentPayloadVersion, !container.contains(launchStateKey) {
            throw DecodingError.keyNotFound(
                launchStateKey,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing launch-state payload.")
            )
        }
        let digestKey = PrivateStoreCodingKey("requestDigest")
        var expected = Set(Keys.allCases.map(\.rawValue))
        if version == Self.currentPayloadVersion {
            expected.insert(payloadVersionKey.stringValue)
            expected.insert(launchStateKey.stringValue)
        }
        if container.contains(digestKey) {
            let digest = try container.decode(String.self, forKey: digestKey)
            guard PrivatePersistenceKey.isFingerprint(digest) else {
                throw DecodingError.dataCorruptedError(forKey: digestKey, in: container, debugDescription: "Invalid configuration request digest.")
            }
            requestDigest = digest
            expected.insert(digestKey.stringValue)
        } else {
            requestDigest = nil
        }
        try Self.requireExactKeys(container, expected: expected, decoder: decoder)
        payloadVersion = version
        id = try container.decode(ConfigSnapshotID.self, forKey: PrivateStoreCodingKey("id"))
        scope = try container.decode(SettingScope.self, forKey: PrivateStoreCodingKey("scope"))
        settings = try container.decode([PrivateConfigurationSettingPayload].self, forKey: PrivateStoreCodingKey("settings"))
        compatibilityEntries = try container.decode(
            [PrivateConfigurationCompatibilityPayload].self,
            forKey: PrivateStoreCodingKey("compatibilityEntries")
        )
        applicationLaunchState = version == Self.currentPayloadVersion
            ? try container.decodeIfPresent(M01LaunchState.self, forKey: launchStateKey)
            : nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        if payloadVersion == Self.currentPayloadVersion {
            try container.encode(payloadVersion, forKey: PrivateStoreCodingKey("payloadVersion"))
        }
        try container.encode(id, forKey: PrivateStoreCodingKey("id"))
        try container.encode(scope, forKey: PrivateStoreCodingKey("scope"))
        try container.encode(settings, forKey: PrivateStoreCodingKey("settings"))
        try container.encode(compatibilityEntries, forKey: PrivateStoreCodingKey("compatibilityEntries"))
        if payloadVersion == Self.currentPayloadVersion {
            try container.encode(applicationLaunchState, forKey: PrivateStoreCodingKey("applicationLaunchState"))
        }
        try container.encodeIfPresent(requestDigest, forKey: PrivateStoreCodingKey("requestDigest"))
    }

    private static func requireExactKeys(
        _ container: KeyedDecodingContainer<PrivateStoreCodingKey>,
        expected: Set<String>,
        decoder: Decoder
    ) throws {
        let actual = Set(container.allKeys.map(\.stringValue))
        guard actual == expected else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid settings payload shape."))
        }
    }
}

private struct PrivateConfigurationSettingPayload: Codable, Sendable {
    let id: String
    let scope: SettingScope
    let valuePayload: PrivateSettingValuePayload
    let businessOwner: ConfigurationModule

    init(_ setting: ConfigurationSetting) {
        id = setting.identity.id.rawValue
        scope = setting.identity.scope
        valuePayload = PrivateSettingValuePayload(setting.value)
        businessOwner = setting.businessOwner
    }

    var value: ConfigurationSetting {
        get throws {
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(id), scope: scope),
                value: try valuePayload.value,
                businessOwner: businessOwner
            )
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let expected: Set<String> = ["id", "scope", "value", "businessOwner"]
        guard Set(container.allKeys.map(\.stringValue)) == expected else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid setting payload shape."))
        }
        id = try container.decode(String.self, forKey: PrivateStoreCodingKey("id"))
        scope = try container.decode(SettingScope.self, forKey: PrivateStoreCodingKey("scope"))
        valuePayload = try container.decode(PrivateSettingValuePayload.self, forKey: PrivateStoreCodingKey("value"))
        businessOwner = try container.decode(ConfigurationModule.self, forKey: PrivateStoreCodingKey("businessOwner"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(id, forKey: PrivateStoreCodingKey("id"))
        try container.encode(scope, forKey: PrivateStoreCodingKey("scope"))
        try container.encode(valuePayload, forKey: PrivateStoreCodingKey("value"))
        try container.encode(businessOwner, forKey: PrivateStoreCodingKey("businessOwner"))
    }
}

private struct PrivateConfigurationCompatibilityPayload: Codable, Sendable {
    let legacyKey: String
    let valuePayload: PrivateSettingValuePayload

    init(_ entry: ConfigurationCompatibilityEntry) {
        legacyKey = entry.legacyKey
        valuePayload = PrivateSettingValuePayload(entry.value)
    }

    var value: ConfigurationCompatibilityEntry {
        get throws { try ConfigurationCompatibilityEntry(legacyKey: legacyKey, value: valuePayload.value) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let expected: Set<String> = ["legacyKey", "value"]
        guard Set(container.allKeys.map(\.stringValue)) == expected else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid compatibility payload shape."))
        }
        legacyKey = try container.decode(String.self, forKey: PrivateStoreCodingKey("legacyKey"))
        valuePayload = try container.decode(PrivateSettingValuePayload.self, forKey: PrivateStoreCodingKey("value"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(legacyKey, forKey: PrivateStoreCodingKey("legacyKey"))
        try container.encode(valuePayload, forKey: PrivateStoreCodingKey("value"))
    }
}

private struct PrivateSettingValuePayload: Codable, Sendable {
    let kind: SettingValueKind
    let boolean: Bool?
    let integer: Int64?
    let decimalBits: UInt64?
    let string: String?
    let dateBits: UInt64?
    let stringList: [String]?
    let stringMap: [PrivateSettingMapEntryPayload]?

    init(_ value: SettingValue) {
        kind = value.kind
        boolean = value.booleanValue
        integer = value.integerValue
        decimalBits = value.decimalValue?.bitPattern
        string = value.stringValue
        dateBits = value.dateValue.map { $0.timeIntervalSinceReferenceDate.bitPattern }
        stringList = value.stringListValue
        stringMap = value.stringMapValue?.entries.map(PrivateSettingMapEntryPayload.init)
    }

    var value: SettingValue {
        get throws {
            switch kind {
            case .boolean:
                guard let boolean else { throw Self.invalid() }
                return SettingValue(boolean: boolean)
            case .integer:
                guard let integer else { throw Self.invalid() }
                return SettingValue(integer: integer)
            case .decimal:
                guard let decimalBits else { throw Self.invalid() }
                return try SettingValue(decimal: Double(bitPattern: decimalBits))
            case .string:
                guard let string else { throw Self.invalid() }
                return try SettingValue(string: string)
            case .date:
                guard let dateBits else { throw Self.invalid() }
                return try SettingValue(date: Date(timeIntervalSinceReferenceDate: Double(bitPattern: dateBits)))
            case .stringList:
                guard let stringList else { throw Self.invalid() }
                return try SettingValue(stringList: stringList)
            case .stringMap:
                guard let stringMap else { throw Self.invalid() }
                let entries = try stringMap.map { try SettingMapEntry(key: $0.key, value: $0.value) }
                return SettingValue(stringMap: try SettingStringMap(entries: entries))
            }
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let keys = Set(container.allKeys.map(\.stringValue))
        kind = try container.decode(SettingValueKind.self, forKey: PrivateStoreCodingKey("kind"))
        let field: String
        switch kind {
        case .boolean: field = "boolean"
        case .integer: field = "integer"
        case .decimal: field = "decimalBits"
        case .string: field = "string"
        case .date: field = "dateBits"
        case .stringList: field = "stringList"
        case .stringMap: field = "stringMap"
        }
        guard keys == ["kind", field] else { throw Self.invalid() }
        boolean = try container.decodeIfPresent(Bool.self, forKey: PrivateStoreCodingKey("boolean"))
        integer = try container.decodeIfPresent(Int64.self, forKey: PrivateStoreCodingKey("integer"))
        decimalBits = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("decimalBits"))
        string = try container.decodeIfPresent(String.self, forKey: PrivateStoreCodingKey("string"))
        dateBits = try container.decodeIfPresent(UInt64.self, forKey: PrivateStoreCodingKey("dateBits"))
        stringList = try container.decodeIfPresent([String].self, forKey: PrivateStoreCodingKey("stringList"))
        stringMap = try container.decodeIfPresent([PrivateSettingMapEntryPayload].self, forKey: PrivateStoreCodingKey("stringMap"))
        _ = try value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(kind, forKey: PrivateStoreCodingKey("kind"))
        switch kind {
        case .boolean: try container.encode(boolean, forKey: PrivateStoreCodingKey("boolean"))
        case .integer: try container.encode(integer, forKey: PrivateStoreCodingKey("integer"))
        case .decimal: try container.encode(decimalBits, forKey: PrivateStoreCodingKey("decimalBits"))
        case .string: try container.encode(string, forKey: PrivateStoreCodingKey("string"))
        case .date: try container.encode(dateBits, forKey: PrivateStoreCodingKey("dateBits"))
        case .stringList: try container.encode(stringList, forKey: PrivateStoreCodingKey("stringList"))
        case .stringMap: try container.encode(stringMap, forKey: PrivateStoreCodingKey("stringMap"))
        }
    }

    private static func invalid() -> Failure {
        PrivateStoreFailure.make(.integrityFailure)
    }
}

private struct PrivateSettingMapEntryPayload: Codable, Sendable {
    let key: String
    let value: String

    init(_ entry: SettingMapEntry) { key = entry.key; value = entry.value }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == ["key", "value"] else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid map entry shape."))
        }
        key = try container.decode(String.self, forKey: PrivateStoreCodingKey("key"))
        value = try container.decode(String.self, forKey: PrivateStoreCodingKey("value"))
        _ = try SettingMapEntry(key: key, value: value)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(key, forKey: PrivateStoreCodingKey("key"))
        try container.encode(value, forKey: PrivateStoreCodingKey("value"))
    }
}

private struct PrivateProviderRecordPayload: Codable, Sendable {
    let stateID: ProviderStateID
    let scope: ProviderScope
    let revision: ProviderStateRevision
    let provisioningStatus: ADIProvisioningStatus
    let adiIdentifierReference: SecretRef?
    let adiBlobReference: SecretRef?
    let libraryManifestDigest: ByStoreDomain.SHA256Digest?
    let protectedGenerations: ContextGenerations

    private enum Keys: String, CaseIterable { case stateID, scope, revision, provisioningStatus, adiIdentifierReference, adiBlobReference, libraryManifestDigest, protectedGenerations }

    init(
        stateID: ProviderStateID,
        scope: ProviderScope,
        revision: ProviderStateRevision,
        provisioningStatus: ADIProvisioningStatus,
        adiIdentifierReference: SecretRef?,
        adiBlobReference: SecretRef?,
        libraryManifestDigest: ByStoreDomain.SHA256Digest?,
        protectedGenerations: ContextGenerations
    ) {
        self.stateID = stateID
        self.scope = scope
        self.revision = revision
        self.provisioningStatus = provisioningStatus
        self.adiIdentifierReference = adiIdentifierReference
        self.adiBlobReference = adiBlobReference
        self.libraryManifestDigest = libraryManifestDigest
        self.protectedGenerations = protectedGenerations
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        guard Set(container.allKeys.map(\.stringValue)) == Set(Keys.allCases.map(\.rawValue)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid provider payload shape."))
        }
        stateID = try container.decode(ProviderStateID.self, forKey: PrivateStoreCodingKey("stateID"))
        scope = try container.decode(ProviderScope.self, forKey: PrivateStoreCodingKey("scope"))
        revision = try container.decode(ProviderStateRevision.self, forKey: PrivateStoreCodingKey("revision"))
        provisioningStatus = try container.decode(ADIProvisioningStatus.self, forKey: PrivateStoreCodingKey("provisioningStatus"))
        adiIdentifierReference = try container.decodeIfPresent(SecretRef.self, forKey: PrivateStoreCodingKey("adiIdentifierReference"))
        adiBlobReference = try container.decodeIfPresent(SecretRef.self, forKey: PrivateStoreCodingKey("adiBlobReference"))
        libraryManifestDigest = try container.decodeIfPresent(SHA256Digest.self, forKey: PrivateStoreCodingKey("libraryManifestDigest"))
        protectedGenerations = try container.decode(ContextGenerations.self, forKey: PrivateStoreCodingKey("protectedGenerations"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(stateID, forKey: PrivateStoreCodingKey("stateID"))
        try container.encode(scope, forKey: PrivateStoreCodingKey("scope"))
        try container.encode(revision, forKey: PrivateStoreCodingKey("revision"))
        try container.encode(provisioningStatus, forKey: PrivateStoreCodingKey("provisioningStatus"))
        try container.encode(adiIdentifierReference, forKey: PrivateStoreCodingKey("adiIdentifierReference"))
        try container.encode(adiBlobReference, forKey: PrivateStoreCodingKey("adiBlobReference"))
        try container.encode(libraryManifestDigest, forKey: PrivateStoreCodingKey("libraryManifestDigest"))
        try container.encode(protectedGenerations, forKey: PrivateStoreCodingKey("protectedGenerations"))
    }
}

private struct PrivateArtifactRecordPayload: Codable, Sendable {
    let id: ArtifactID
    let byteCount: UInt64
    let manifestID: ManifestID?
    let storageReferenceID: UUID

    init(id: ArtifactID, byteCount: UInt64, manifestID: ManifestID?, storageReferenceID: UUID) {
        self.id = id
        self.byteCount = byteCount
        self.manifestID = manifestID
        self.storageReferenceID = storageReferenceID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PrivateStoreCodingKey.self)
        let keys = Set(container.allKeys.map(\.stringValue))
        let required = Set(["id", "byteCount", "storageReferenceID"])
        let allowed = required.union(["manifestID"])
        guard required.isSubset(of: keys), keys.isSubset(of: allowed) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "The artifact record payload has an unsupported shape."
            ))
        }
        id = try container.decode(ArtifactID.self, forKey: PrivateStoreCodingKey("id"))
        byteCount = try container.decode(UInt64.self, forKey: PrivateStoreCodingKey("byteCount"))
        manifestID = try container.decodeIfPresent(ManifestID.self, forKey: PrivateStoreCodingKey("manifestID"))
        storageReferenceID = try container.decode(UUID.self, forKey: PrivateStoreCodingKey("storageReferenceID"))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PrivateStoreCodingKey.self)
        try container.encode(id, forKey: PrivateStoreCodingKey("id"))
        try container.encode(byteCount, forKey: PrivateStoreCodingKey("byteCount"))
        try container.encodeIfPresent(manifestID, forKey: PrivateStoreCodingKey("manifestID"))
        try container.encode(storageReferenceID, forKey: PrivateStoreCodingKey("storageReferenceID"))
    }

    func reconstruct() throws -> ArtifactRef {
        try ArtifactRef(
            id: id,
            byteCount: byteCount,
            manifestID: manifestID,
            storageReferenceID: storageReferenceID
        )
    }
}

private struct PrivateStoreCodingKey: CodingKey, Hashable {
    let stringValue: String
    let intValue: Int?

    init(_ stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

enum PrivatePersistenceKey {
    private struct KeyMaterial: Codable {
        let owner: Int16
        let kind: Int16
        let components: [Data]
    }

    private struct ScopeMaterial: Codable {
        let scope: Scope
        let generations: ContextGenerations
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        let decoded = try JSONDecoder().decode(type, from: data)
        // v1 accepts only the exact sorted-key representation produced by this codec. Besides
        // making the byte format deterministic, this rejects unknown nested JSON members that
        // synthesized Codable decoders would otherwise ignore.
        guard try encode(decoded) == data else {
            throw PrivateStoreFailure.make(.integrityFailure)
        }
        return decoded
    }

    static func scope(_ scope: Scope, generations: ContextGenerations) throws -> String {
        let material = try encode(ScopeMaterial(scope: scope, generations: generations))
        return fingerprint(material)
    }

    static func configurationSnapshot(id: ConfigSnapshotID, scope: SettingScope) throws -> String {
        guard id.scope == scope.identity else { throw PrivateStoreFailure.make(.integrityFailure) }
        guard let provider = scope.providerID else { return try record(.configuration(id)) }
        let key = KeyMaterial(owner: ownerCode(.configuration), kind: 1, components: [try encode(id), try encode(provider)])
        return fingerprint(try encode(key))
    }

    static func providerRegistryCompanion(snapshotID: ConfigSnapshotID) throws -> String {
        guard snapshotID.scope.accountID == nil, snapshotID.scope.teamID == nil,
              snapshotID.scope.deviceID == nil, snapshotID.scope.appID == nil,
              snapshotID.scope.sourceID == nil else {
            throw PrivateStoreFailure.make(.integrityFailure, scope: snapshotID.scope)
        }
        let key = KeyMaterial(
            owner: ownerCode(.configuration), kind: 20,
            components: [try encode(snapshotID), try encode(snapshotID.scope)]
        )
        return fingerprint(try encode(key))
    }

    static func record(_ key: StoreRecordKey) throws -> String {
        let kind: Int16
        let components: [Data]
        switch key {
        case .configuration(let value): kind = 1; components = [try encode(value)]
        case .configurationRetention(let value): kind = 19; components = [try encode(value)]
        case .account(let value): kind = 2; components = [try encode(value)]
        case .teamMembership(let value): kind = 3; components = [try encode(value)]
        case .session(let value): kind = 4; components = [try encode(value)]
        case .provider(let value): kind = 5; components = [try encode(value)]
        case .identity(let value): kind = 6; components = [try encode(value)]
        case .identityLifecycle(let value): kind = 23; components = [try encode(value)]
        case .profileSet(let operation, let revision): kind = 7; components = [try encode(operation), try encode(revision)]
        case .portalAppID(let value):
            kind = 24
            components = [try encode(PrivatePortalResourceKeyPayload(value))]
        case .portalSnapshot(let scope, let kindValue, let revision):
            kind = 8
            components = [try encode(scope), Data(kindValue.rawValue.utf8), try encode(revision.rawValue)]
        case .device(let value): kind = 9; components = [try encode(value)]
        case .pairing(let value): kind = 10; components = [try encode(value)]
        case .installedApplication(let value): kind = 11; components = [try encode(value)]
        case .catalogApplication(let value): kind = 12; components = [try encode(value)]
        case .artifact(let value): kind = 13; components = [try encode(value)]
        case .signingArtifact(let value): kind = 14; components = [try encode(value)]
        case .backup(let value): kind = 15; components = [try encode(value)]
        case .operation(let value): kind = 16; components = [try encode(value)]
        case .notification(let value): kind = 17; components = [try encode(value)]
        case .widget(let value): kind = 18; components = [try encode(value)]
        case .m17DatabaseMaintenance(let value): kind = 21; components = [try encode(value)]
        }
        let material = try encode(KeyMaterial(owner: ownerCode(key.owner), kind: kind, components: components))
        return fingerprint(material)
    }

    static func ownerCode(_ owner: StoreOwner) -> Int16 {
        switch owner {
        case .configuration: 1
        case .accounts: 2
        case .anisette: 3
        case .identities: 4
        case .provisioning: 5
        case .portal: 6
        case .devices: 7
        case .appManagement: 8
        case .catalog: 9
        case .artifacts: 10
        case .backups: 11
        case .operations: 12
        case .notifications: 13
        case .widgets: 14
        case .accountTransfer: 15
        case .persistenceSecurity: 16
        }
    }

    static func isFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// ADR-031 has a single M17 writer. This path does not use a generic operation owner or a
// cleanup dispatch capability. The installation journal revision is independent of M06's
// scoped inventory revision.
extension PrivateStore {
    private enum PortalCertificateChange: Sendable {
        case reserve(PortalCertificateAuthorization)
        case claim(PortalCertificateAuthorization, PortalCertificateObservation, PortalCertificateJournalRecord, RequestID)
        case outcome(PortalCertificateOutcomeEvidence)
        case closeUnclaimed(PortalCertificateJournalRecord)
        case ownerSettlement(PortalCertificateOwnerTransition)
    }

    private struct PortalCertificateChangeResult: Sendable {
        let record: PortalCertificateJournalRecord
        let changed: Bool
        let fences: [RecoveryPhysicalResourceIdentity]
        var revokedSigningKeys: [RecoveryPhysicalResourceIdentity]? = nil
    }

    func readPortalCertificateRecord(_ identity: PortalCertificateJournalIdentity, schema: StoreSchema) async throws
    -> PortalCertificateJournalRecord? {
        try identity.validate()
        return try await readPortalCertificate(scope: identity.scope, schema: schema) {
            try Self.exactPortalCertificateRecord(identity, in: $0)
        }
    }

    func readPortalCertificateRecord(_ request: IdentityCertificateRevocationRequest, schema: StoreSchema) async throws
    -> PortalCertificateJournalRecord? {
        try await readPortalCertificate(scope: request.identity.scope, schema: schema) { rows in
            let key = PortalCertificateJournalIdentity.journalKey(
                installationID: request.identity.scope.installationID, operationID: request.operation.operationID)
            guard let record = rows.portalCertificateRecords[key] else { return nil }
            guard record.identity.matches(request) else {
                throw PortalTransportFailure.make(.userRejected, scope: request.identity.scope)
            }
            return record
        }
    }

    private func readPortalCertificate(scope: Scope, schema: StoreSchema,
        resolve: @escaping @Sendable (RecoveryRows) throws -> PortalCertificateJournalRecord?
    ) async throws -> PortalCertificateJournalRecord? {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let (context, _) = try portalCertificateWriter(scope: scope, schema: schema)
            let installation = installationID
            let result = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                let rows = try Self.readRecoveryRows(schema: schema, installationID: installation,
                                                     revision: revision, in: context)
                return try resolve(rows)
            }
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }

    func closeUnclaimedPortalCertificate(_ reservation: PortalCertificateJournalRecord, schema: StoreSchema) async throws
    -> PortalCertificateJournalRecord {
        try await certificateResolution(.closeUnclaimed(reservation), identity: reservation.identity, schema: schema)
    }

    func settlePortalCertificateOwnerTransition(_ transition: PortalCertificateOwnerTransition, schema: StoreSchema)
    async throws -> PortalCertificateJournalRecord {
        try await certificateResolution(.ownerSettlement(transition), identity: transition.record.identity, schema: schema)
    }

    private func certificateResolution(_ change: PortalCertificateChange, identity: PortalCertificateJournalIdentity,
                                       schema: StoreSchema) async throws -> PortalCertificateJournalRecord {
        guard schema.version >= Self.certificateRevocationWriterSchemaVersion else {
            throw PortalTransportFailure.make(.unavailable, scope: identity.scope)
        }
        let result = try await mutatePortalCertificate(change, identity: identity, schema: schema)
        guard case .existing(let record) = result else {
            throw PortalTransportFailure.make(.invariantViolation, scope: identity.scope)
        }
        return record
    }

    func reservePortalCertificate(_ request: PortalCertificateAuthorization, schema: StoreSchema) async throws
    -> PortalCertificateAdmissionResult {
        try await mutatePortalCertificate(.reserve(request), identity: request.identity, schema: schema)
    }

    func submitPortalCertificate(
        _ request: PortalCertificateAuthorization,
        fresh: PortalCertificateObservation,
        expected: PortalCertificateJournalRecord,
        prepared: PortalPreparedRevocation,
        schema: StoreSchema
    ) async throws -> PortalCertificateAdmissionResult {
        try await mutatePortalCertificate(
            .claim(request, fresh, expected, prepared.requestID), identity: request.identity, schema: schema,
            prepared: prepared, deadline: request.original.binding.intent.deadline
        )
    }

    func recordPortalCertificateOutcome(_ evidence: PortalCertificateOutcomeEvidence, schema: StoreSchema) async throws
    -> PortalCertificateJournalRecord {
        let result = try await mutatePortalCertificate(.outcome(evidence), identity: evidence.exactIdentity, schema: schema)
        switch result {
        case .existing(let record), .refused(let record): return record
        case .reserved, .submitted: throw PortalTransportFailure.make(.invariantViolation, scope: evidence.exactIdentity.scope)
        }
    }

    private func portalCertificateWriter(scope: Scope, schema: StoreSchema) throws
    -> (NSManagedObjectContext, StoreMigrationAuthority) {
        guard writerAuthorized, scope.installationID == installationID,
              schema.version >= Self.portalCertificateWriterSchemaVersion, case .ready = readiness,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld else {
            throw PrivateStoreFailure.make(.unavailable, scope: scope)
        }
        return (context, storeAuthority)
    }

    private func mutatePortalCertificate(
        _ change: PortalCertificateChange,
        identity: PortalCertificateJournalIdentity,
        schema: StoreSchema,
        prepared: PortalPreparedRevocation? = nil,
        deadline: MonotonicDeadline? = nil
    ) async throws -> PortalCertificateAdmissionResult {
        let cancellation = PortalHandoffCancellation()
        return try await withTaskCancellationHandler {
            try await performPortalCertificateChange(change, identity: identity, schema: schema,
                prepared: prepared, deadline: deadline, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func performPortalCertificateChange(
        _ change: PortalCertificateChange,
        identity: PortalCertificateJournalIdentity,
        schema: StoreSchema,
        prepared: PortalPreparedRevocation?,
        deadline: MonotonicDeadline?,
        cancellation: PortalHandoffCancellation
    ) async throws -> PortalCertificateAdmissionResult {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquireAdmissionBarrier()
        do {
            try identity.validate()
            let (context, storeAuthority) = try portalCertificateWriter(scope: identity.scope, schema: schema)
            try await gate.requireReservationState(for: installationID, authority: storeAuthority)
            try applyFileProtectionIfPresent(phase: .beforeCommit)
            let clock = self.clock
            let installation = installationID
            let fault = armedFault
            switch fault {
            case .diskFullBeforeSave, .failAfterFirstMutation, .unknownBeforeSave, .saveFailedBeforeCommit, .unknownAfterSave:
                armedFault = .none
            default: break
            }
            let result = try await context.perform {
                try Self.applyPortalCertificateChange(change, identity: identity, schema: schema,
                    installation: installation, clock: clock, cancellation: cancellation, fault: fault,
                    context: context)
            }
            if result.changed {
                do {
                    try applyFileProtectionIfPresent(phase: .afterCommit)
                } catch {
                    throw PrivateStoreFailure.make(.unknownOutcome, operation: identity.operation, scope: identity.scope,
                                                   certainty: .unknown, phase: .committing)
                }
                await gate.restoreReservations(for: installationID, authority: storeAuthority, identities: result.fences,
                                               revokedSigningKeys: result.revokedSigningKeys)
            }
            // The M03 fence encloses this entire call. The M17 barrier is held over the
            // confirmed claim and synchronous request acceptance. The response is awaited outside both.
            let delivery: PortalCertificateAdmissionResult
            if result.changed, let prepared, let deadline {
                if let submitted = cancellation.handoff(at: clock, deadline: deadline, prepared: prepared) {
                    delivery = .submitted(result.record, submitted)
                } else {
                    delivery = .refused(result.record)
                }
            } else if result.changed, case .reserve = change {
                delivery = .reserved(result.record)
            } else {
                delivery = .existing(result.record)
            }
            await gate.release()
            return delivery
        } catch {
            if let failure = error as? Failure, failure.code == .unknownOutcome {
                await gate.suspendReservations(for: installationID)
            }
            await gate.release()
            if let failure = error as? Failure { throw failure }
            throw PrivateStoreFailure.make(.persistenceFailure, operation: identity.operation, scope: identity.scope)
        }
    }

    private static func applyPortalCertificateChange(
        _ change: PortalCertificateChange,
        identity: PortalCertificateJournalIdentity,
        schema: StoreSchema,
        installation: InstallationID,
        clock: any MonotonicClock,
        cancellation: PortalHandoffCancellation,
        fault: PrivateStoreFault,
        context: NSManagedObjectContext
    ) throws -> PortalCertificateChangeResult {
        var saving = false
        do {
            context.refreshAllObjects()
            let revision = try storeMetadataRevision(schema: schema, installationID: installation, in: context)
            let rows = try readRecoveryRows(schema: schema, installationID: installation, revision: revision, in: context)
            let current = try exactPortalCertificateRecord(identity, in: rows)
            let (nextRevision, overflow) = revision.addingReportingOverflow(1)
            guard !overflow else { throw PortalTransportFailure.make(.invariantViolation, scope: identity.scope) }
            let next: PortalCertificateJournalRecord
            let deadline: MonotonicDeadline?
            switch change {
            case .reserve(let request):
                if let current { return PortalCertificateChangeResult(record: current, changed: false, fences: rows.identities) }
                guard rows.count < 100_000,
                      request.ownerLeafReference == nil || schema.version >= certificateRevocationWriterSchemaVersion else {
                    throw PortalTransportFailure.make(.unavailable, scope: identity.scope)
                }
                let physical = try validatePortalCertificateAdmission(request, fresh: nil, identity: identity,
                    revision: revision, schema: schema, clock: clock, cancellation: cancellation, context: context)
                guard !rows.portalEffectIDs.contains(identity.effect),
                      !rows.portalCertificateRecords.values.contains(where: {
                          $0.identity.operation.operationID == identity.operation.operationID
                              || $0.identity.operation.attemptID == identity.operation.attemptID
                              || $0.identity.intent.attemptID == identity.intent.attemptID
                              || $0.identity.consent == identity.consent
                      }), !rows.identities.contains(where: { $0.conflicts(with: physical) }) else {
                    throw PortalTransportFailure.make(.userRejected, scope: identity.scope)
                }
                next = PortalCertificateJournalRecord(identity: identity, reservedRevision: nextRevision,
                    protectedResources: [physical], revision: nextRevision, claim: nil, outcome: nil,
                    ownerLeafReference: request.ownerLeafReference)
                deadline = request.original.binding.intent.deadline
            case .claim(let request, let fresh, let expected, let requestID):
                guard let current, expected.identity == identity else {
                    throw PortalTransportFailure.make(.unavailable, scope: identity.scope)
                }
                if current.claim != nil || current.outcome != nil {
                    return PortalCertificateChangeResult(record: current, changed: false, fences: rows.identities)
                }
                guard current == expected else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                let physical = try validatePortalCertificateAdmission(request, fresh: fresh, identity: identity,
                    revision: revision, schema: schema, clock: clock, cancellation: cancellation, context: context)
                guard current.protectedResources == [physical], current.ownerLeafReference == request.ownerLeafReference else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                var claimed = current
                claimed.revision = nextRevision
                claimed.claim = PortalCertificateJournalRecord.Claim(id: UUID(), requestID: requestID)
                next = claimed
                deadline = request.original.binding.intent.deadline
            case .outcome(let evidence):
                guard let current, current.claim == evidence.exactClaim else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                if let outcome = current.outcome {
                    guard outcome == evidence.verifiedOutcome else {
                        throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
                    }
                    return PortalCertificateChangeResult(record: current, changed: false, fences: rows.identities)
                }
                var settled = current
                settled.outcome = evidence.verifiedOutcome
                settled.revision = nextRevision
                next = settled
                deadline = nil
            case .closeUnclaimed(let reserved):
                guard let current, current.identity == reserved.identity else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                if current.claim != nil || current.outcome != nil {
                    return PortalCertificateChangeResult(record: current, changed: false, fences: rows.identities)
                }
                guard current == reserved, current.ownerLeafReference != nil else {
                    throw PortalTransportFailure.make(.userRejected, scope: identity.scope)
                }
                var closed = current
                closed.outcome = .notDispatched
                closed.revision = nextRevision
                next = closed
                deadline = nil
            case .ownerSettlement(let transition):
                guard let current, current.outcome == .confirmedSuccess,
                      current.claim == transition.record.claim, let claim = current.claim else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                if current.ownerSettlement != nil {
                    return PortalCertificateChangeResult(record: current, changed: false, fences: rows.identities)
                }
                guard current == transition.record else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
                }
                let committedInventory = try applyRevokedIdentity(transition, identity: identity, revision: revision,
                    schema: schema, clock: clock, cancellation: cancellation, context: context)
                var completed = current
                completed.ownerSettlement = .init(claimID: claim.id, outcomeRevision: current.revision,
                    identityRevision: transition.revoked.identity.revision.rawValue, inventoryRevision: committedInventory)
                completed.revision = nextRevision
                next = completed
                deadline = transition.resolution.deadline
            }
            try next.validate(rowRevision: nextRevision, maximumRevision: nextRevision)
            try writeJournalRecoveryRecord(next, kind: .portalCertificateDispatch, key: identity.key,
                scope: identity.scope, generations: identity.generations, operation: identity.operation,
                revision: nextRevision, context: context)
            try incrementStoreRevision(schema: schema, installationID: installation, in: context)
            if let deadline {
                try checkPortalCertificateDeadline(deadline, cancellation: cancellation, clock: clock, scope: identity.scope)
            }
            switch fault {
            case .diskFullBeforeSave, .failAfterFirstMutation, .saveFailedBeforeCommit:
                throw PrivateStoreFailure.make(.persistenceFailure, operation: identity.operation, scope: identity.scope)
            case .unknownBeforeSave:
                throw PrivateStoreFailure.make(.unknownOutcome, operation: identity.operation, scope: identity.scope,
                                               certainty: .unknown, phase: .committing)
            default: break
            }
            let admission = try readRecoveryRows(schema: schema, installationID: installation,
                                                 revision: nextRevision, in: context)
            // Check after all pre-save work. A claimed row alone never authorizes a submission.
            if let deadline {
                try checkPortalCertificateDeadline(deadline, cancellation: cancellation, clock: clock, scope: identity.scope)
            }
            saving = true
            try context.save()
            if fault == .unknownAfterSave {
                throw PrivateStoreFailure.make(.unknownOutcome, operation: identity.operation, scope: identity.scope,
                                               certainty: .unknown, phase: .committing)
            }
            return PortalCertificateChangeResult(record: next, changed: true, fences: admission.identities,
                                                 revokedSigningKeys: admission.revokedSigningKeys)
        } catch {
            context.rollback()
            context.refreshAllObjects()
            if saving {
                throw PrivateStoreFailure.make(.unknownOutcome, operation: identity.operation, scope: identity.scope,
                                               certainty: .unknown, phase: .committing)
            }
            throw error
        }
    }

    private static func exactPortalCertificateRecord(
        _ identity: PortalCertificateJournalIdentity, in rows: RecoveryRows
    ) throws -> PortalCertificateJournalRecord? {
        guard let record = rows.portalCertificateRecords[identity.key] else { return nil }
        guard record.identity == identity else {
            throw PortalTransportFailure.make(.userRejected, scope: identity.scope)
        }
        return record
    }

    private static func validatePortalCertificateAdmission(
        _ request: PortalCertificateAuthorization,
        fresh: PortalCertificateObservation?,
        identity: PortalCertificateJournalIdentity,
        revision: UInt64,
        schema: StoreSchema,
        clock: any MonotonicClock,
        cancellation: PortalHandoffCancellation,
        context: NSManagedObjectContext
    ) throws -> RecoveryPhysicalResourceIdentity {
        let binding = request.original.binding
        let now = clock.now()
        try checkPortalCertificateDeadline(binding.intent.deadline, cancellation: cancellation, clock: clock,
                                           scope: identity.scope)
        try binding.intent.validate(session: request.signingSession, effect: request.identityEffect, at: now)
        if schema.version >= certificateRevocationWriterSchemaVersion {
            guard request.ownerLeafReference != nil, request.ownerConsent?.matches(request) == true else {
                throw PortalTransportFailure.make(.userRejected, scope: identity.scope)
            }
        }
        guard request.signingSession.reference == binding.sessionReference,
              request.signingSession.leaseID != binding.sessionLeaseID,
              binding.route == .developerPortal
                ? request.original.status == .active
                : schema.version >= certificateRevocationWriterSchemaVersion && request.original.status == .unknown else {
            throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
        }
        let configRevision = try currentRevocationConfiguration(identity, generations: identity.generations,
            revision: revision, schema: schema, context: context)
        let scopeBytes = try PrivatePersistenceKey.encode(identity.scope)
        let generationBytes = try PrivatePersistenceKey.encode(identity.identityGenerations)
        let scopeKey = try PrivatePersistenceKey.scope(identity.scope, generations: identity.identityGenerations)
        let scopeRevision = try currentRevision(for: scopeKey, scopeBytes: scopeBytes,
            generationsBytes: generationBytes, schema: schema, in: context)
        let (inventoryValue, overflow) = scopeRevision.addingReportingOverflow(1)
        guard !overflow, inventoryValue == identity.inventoryRevision,
              case .identityKeyBinding(let current)? = try readValidatedRecord(key: .identity(identity.identityID),
                  owner: .identities, scopeBytes: scopeBytes, generationsBytes: generationBytes,
                  expectedScopeRevision: scopeRevision, schema: schema, in: context),
              current.identity.revision.rawValue == identity.identityRevision,
              current.identity.signingKey == identity.signingKey,
              current.identity.lifecycleStatus.admitsNewCertificateRevocation,
              let materialReference = current.certificateMaterialReference,
              request.ownerLeafReference.map({ $0 == materialReference }) ?? true,
              let hold = RecoveryPhysicalResourceIdentity.from(current.keyReference) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
        }
        let currentIdentity = try IdentityReference(identityID: current.identity.identityID, scope: current.identity.scope,
            generations: current.identity.generations, inventoryRevision: IdentityInventoryRevision(rawValue: inventoryValue),
            identityRevision: current.identity.revision)
        if let fresh {
            try request.original.validateFresh(fresh, effect: request.portalEffect, session: request.portalSession,
                currentIdentity: currentIdentity, currentConfigurationRevision: configRevision, at: clock.now())
        } else {
            try request.original.validateForReservation(effect: request.portalEffect, session: request.portalSession,
                currentIdentity: currentIdentity, currentConfigurationRevision: configRevision, at: clock.now())
        }
        return hold
    }

    private static func currentRevocationConfiguration(
        _ identity: PortalCertificateJournalIdentity, generations: ContextGenerations,
        revision: UInt64, schema: StoreSchema, context: NSManagedObjectContext
    ) throws -> ConfigurationRevision {
        let configScope = identity.configurationScope
        let currentConfig = try latestConfigurationInWriter(configScope, schema: schema,
            installationID: identity.scope.installationID,
            scopeBytes: PrivatePersistenceKey.encode(configScope.identity), context: context)
        let configRevision = currentConfig?.revision ?? ConfigurationRevision(rawValue: 0)
        let generationState = try ConfigurationGenerationAdmissionStorage.read(schema: schema,
            installation: identity.scope.installationID, storeRevision: revision, in: context)
        guard generationState.pending == nil else {
            throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
        }
        let receipts = try ConfigurationGenerationAdmissionStorage.committedReceipts(in: generationState,
                                                                                     schema: schema, context: context)
        for receipt in receipts where receipt.intent.registration.owner == .accounts {
            guard receipt.intent.proposed.corroborates(generations, in: identity.scope, owner: .accounts) else {
                throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
            }
        }
        return configRevision
    }

    private static func applyRevokedIdentity(
        _ transition: PortalCertificateOwnerTransition, identity: PortalCertificateJournalIdentity,
        revision: UInt64, schema: StoreSchema, clock: any MonotonicClock,
        cancellation: PortalHandoffCancellation, context: NSManagedObjectContext
    ) throws -> UInt64 {
        let resolution = transition.resolution
        let owner = resolution.owner
        let now = clock.now()
        try checkPortalCertificateDeadline(resolution.deadline, cancellation: cancellation, clock: clock, scope: identity.scope)
        try transition.session.validate(scope: owner, purpose: .signingIdentity, at: now)
        guard resolution.deadline.instant <= transition.session.deadline.instant,
              owner.scope == identity.scope,
              owner.generations.account == identity.identityGenerations.account,
              owner.generations.team == identity.identityGenerations.team,
              try currentRevocationConfiguration(identity, generations: owner.generations,
                  revision: revision, schema: schema, context: context) == resolution.configurationRevision else {
            throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
        }
        let scopeBytes = try PrivatePersistenceKey.encode(identity.scope)
        let generationsBytes = try PrivatePersistenceKey.encode(identity.identityGenerations)
        let scopeKey = try PrivatePersistenceKey.scope(identity.scope, generations: identity.identityGenerations)
        let scopedRevision = try currentRevision(for: scopeKey, scopeBytes: scopeBytes, generationsBytes: generationsBytes,
                                                  schema: schema, in: context)
        let key = StoreRecordKey.identity(identity.identityID)
        let expected = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: identity.scope,
                                         generations: identity.identityGenerations, value: scopedRevision)
        let next = try expected.successor()
        let (nextInventory, overflow) = next.value.addingReportingOverflow(1)
        guard !overflow, next.value == transition.expectedInventoryRevision,
              case .identityKeyBinding(let current)? = try readValidatedRecord(key: key, owner: .identities,
                  scopeBytes: scopeBytes, generationsBytes: generationsBytes, expectedScopeRevision: scopedRevision,
                  schema: schema, in: context),
              current == transition.prior, current.identity.identityID == identity.identityID,
              current.identity.revision.rawValue == identity.identityRevision,
              current.identity.signingKey == identity.signingKey,
              let admittedLeaf = transition.record.ownerLeafReference,
              current.certificateMaterialReference == admittedLeaf,
              let physical = RecoveryPhysicalResourceIdentity.from(current.keyReference),
              transition.record.protectedResources == [physical],
              try PortalCertificateOwnerTransition.bindingAfterRevocation(current) == transition.revoked else {
            throw PortalTransportFailure.make(.staleGeneration, scope: identity.scope)
        }
        let proposed = OwnerStoreRecord.identityKeyBinding(transition.revoked)
        try proposed.validate(owner: .identities, operation: identity.intent, scope: identity.scope,
                              generations: identity.identityGenerations)
        let fingerprint = try PrivatePersistenceKey.record(key)
        try apply(PrivateEncodedMutation(keyFingerprint: fingerprint, ownerCode: PrivatePersistenceKey.ownerCode(.identities),
            key: key, action: .upsert(PrivateOwnerRecordCodec.encode(proposed))), scopeBytes: scopeBytes,
            generationsBytes: generationsBytes, operationBytes: PrivatePersistenceKey.encode(identity.intent),
            expectedScopeRevision: scopedRevision, schema: schema, in: context)
        try writeRevision(next, key: scopeKey, scopeBytes: scopeBytes, generationsBytes: generationsBytes, in: context)
        return nextInventory
    }

    private static func validateRevocationReadback(_ record: PortalCertificateJournalRecord,
        settlement: PortalCertificateJournalRecord.OwnerSettlement, schema: StoreSchema, in context: NSManagedObjectContext
    ) throws {
        let identity = record.identity
        let scopeBytes = try PrivatePersistenceKey.encode(identity.scope)
        let generationsBytes = try PrivatePersistenceKey.encode(identity.identityGenerations)
        let scopeKey = try PrivatePersistenceKey.scope(identity.scope, generations: identity.identityGenerations)
        let scopedRevision = try currentRevision(for: scopeKey, scopeBytes: scopeBytes, generationsBytes: generationsBytes,
                                                 schema: schema, in: context)
        // The atomic receipt remains historical after an authorized later retirement.
        if let current = try readValidatedRecord(key: .identity(identity.identityID), owner: .identities,
            scopeBytes: scopeBytes, generationsBytes: generationsBytes, expectedScopeRevision: scopedRevision,
            schema: schema, in: context) {
            let report: IdentityReport
            switch current {
            case .identity(let value): report = value
            case .identityKeyBinding(let value): report = value.identity
            default: throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
            }
            guard report.revision.rawValue >= settlement.identityRevision, report.signingKey == identity.signingKey,
                  report.lifecycleStatus == .revoked || report.lifecycleStatus == .deleted else {
                throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
            }
        }
        guard scopedRevision >= settlement.inventoryRevision - 1 else {
            throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
        }
    }

    private static func checkPortalCertificateDeadline(
        _ deadline: MonotonicDeadline, cancellation: PortalHandoffCancellation, clock: any MonotonicClock, scope: Scope
    ) throws {
        guard !cancellation.isCancelled, !Task.isCancelled else {
            throw PortalTransportFailure.make(.cancelled, scope: scope)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw PortalTransportFailure.make(.deadlineExceeded, scope: scope)
        }
    }
}

extension PrivateStore {
    /// Stage and cancel in the M17 recovery journal. A prepared reference is held
    /// before the vault write, and does not become an authenticatable input until it is confirmed.
    enum AccountImportChange: Sendable {
        case reserve(AccountImportRecord)
        case confirm(PendingAccountImportReference, VaultReceipt)
        case bindSigningKey(PendingAccountImportReference, SecretRef)
        case cancel(PendingAccountImportReference)

        var scope: Scope {
            switch self {
            case .reserve(let record): record.scope
            case .confirm(let reference, _), .bindSigningKey(let reference, _), .cancel(let reference): reference.scope
            }
        }

        var operation: OperationIdentity {
            switch self {
            case .reserve(let record): record.operation
            case .confirm(let reference, _), .bindSigningKey(let reference, _), .cancel(let reference): reference.operation
            }
        }
    }

    func accountImportRecord(reference: PendingAccountImportReference, schema: StoreSchema) async throws -> AccountImportRecord? {
        try await inspectAccountImports(scope: reference.scope, schema: schema) { records in
            guard let stored = records[reference.transferID] else { return nil }
            guard stored.operation == reference.operation, stored.candidateID == reference.candidateID,
                  stored.candidateRevision == reference.candidateRevision, stored.digest == reference.digest,
                  stored.scope == reference.scope, stored.generations == reference.generations else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
            }
            return stored
        }
    }

    func accountImportRecord(input: ProtectedTransferInput, schema: StoreSchema) async throws -> AccountImportRecord? {
        try await inspectAccountImports(scope: input.scope, schema: schema) { records in
            guard let stored = records[input.id] else { return nil }
            guard stored.operation == input.operation, stored.scope == input.scope, stored.generations == input.generations else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: input.operation, scope: input.scope)
            }
            return stored
        }
    }

    /// The file fingerprint suppresses bootstrap only with a committed publication in
    /// the exact account scope. Interrupted and cancelled entries have no such authority.
    func accountImportWasPublished(digest: ByStoreDomain.SHA256Digest, scope: Scope, schema: StoreSchema) async throws -> Bool {
        try await inspectAccountImports(scope: scope, schema: schema) { records in
            records.values.first { $0.phase == .published && $0.scope == scope && $0.digest == digest }
        } != nil
    }

    private func inspectAccountImports(
        scope: Scope, schema: StoreSchema,
        resolve: @escaping @Sendable ([UUID: AccountImportRecord]) throws -> AccountImportRecord?
    ) async throws -> AccountImportRecord? {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        let result: AccountImportRecord?
        do {
            let context = try accountImportWriter(scope: scope, schema: schema)
            let installation = installationID
            result = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                let rows = try Self.readRecoveryRows(schema: schema, installationID: installation, revision: revision, in: context)
                return try resolve(rows.accountImports)
            }
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        guard !Task.isCancelled else { throw AccountRepositoryFailure.make(.cancelled, scope: scope) }
        return result
    }

    private func accountImportWriter(scope: Scope, schema: StoreSchema) throws -> NSManagedObjectContext {
        guard writerAuthorized, scope.installationID == installationID,
              schema.version >= Self.accountImportWriterSchemaVersion, case .ready = readiness,
              openedSchema?.id == schema.id, openedSchema?.version == schema.version,
              let context = writerContext, let storeAuthority, storeAuthority.isHeld else {
            throw AccountRepositoryFailure.make(.unavailable, scope: scope)
        }
        return context
    }

    func changeAccountImport(
        _ change: AccountImportChange, schema: StoreSchema, deadline: MonotonicDeadline,
        expectedStoreRevision: StoreRevision? = nil
    ) async throws -> AccountImportRecord {
        let gate = PrivateStoreProcessGate.shared
        let cancellation = ConfigurationGenerationCancellation()
        return try await withTaskCancellationHandler {
            await gate.acquireAdmissionBarrier()
            do {
                let context = try accountImportWriter(scope: change.scope, schema: schema)
                try applyFileProtectionIfPresent(phase: .beforeCommit)
                let installation = installationID
                let clock = self.clock
                let fault = armedFault
                switch fault {
                case .diskFullBeforeSave, .failAfterFirstMutation, .unknownBeforeSave, .saveFailedBeforeCommit, .unknownAfterSave:
                    armedFault = .none
                default: break
                }
                let result = try await context.perform {
                    context.refreshAllObjects()
                    func checkAuthority() throws {
                        if cancellation.isCancelled {
                            throw AccountRepositoryFailure.make(.cancelled, operation: change.operation, scope: change.scope)
                        }
                        if deadline.isExpired(at: clock.now()) {
                            throw AccountRepositoryFailure.make(.deadlineExceeded, operation: change.operation, scope: change.scope)
                        }
                    }
                    try checkAuthority()
                    let current = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                    if let expectedStoreRevision {
                        try expectedStoreRevision.validate(schema: schema, scope: Scope(installationID: installation),
                                                           generations: ContextGenerations())
                        guard expectedStoreRevision.value == current else {
                            throw AccountRepositoryFailure.make(.staleGeneration, operation: change.operation, scope: change.scope)
                        }
                    }
                    let (next, overflow) = current.addingReportingOverflow(1)
                    guard !overflow else { throw AccountRepositoryFailure.make(.invariantViolation, scope: change.scope) }
                    let rows = try Self.readRecoveryRows(schema: schema, installationID: installation, revision: current, in: context)
                    let record = try Self.applyAccountImportChange(change, next: next, rows: rows)
                    if record.revision <= current { return record }
                    var saveStarted = false
                    do {
                        try Self.writeAccountImport(record, in: context)
                        try Self.incrementStoreRevision(schema: schema, installationID: installation, in: context)
                        try checkAuthority()
                        switch fault {
                        case .diskFullBeforeSave, .failAfterFirstMutation, .saveFailedBeforeCommit:
                            throw AccountRepositoryFailure.make(.persistenceFailure, operation: change.operation, scope: change.scope)
                        case .unknownBeforeSave:
                            throw AccountRepositoryFailure.make(.unknownOutcome, operation: change.operation, scope: change.scope)
                        default: break
                        }
                        saveStarted = true
                        try context.save()
                        if fault == .unknownAfterSave {
                            throw AccountRepositoryFailure.make(.unknownOutcome, operation: change.operation, scope: change.scope)
                        }
                        return record
                    } catch {
                        context.rollback()
                        context.refreshAllObjects()
                        if saveStarted {
                            throw AccountRepositoryFailure.make(.unknownOutcome, operation: change.operation, scope: change.scope)
                        }
                        throw error
                    }
                }
                if case .bindSigningKey = change, let authority = storeAuthority {
                    try await refreshAccountImportAdmission(context: context, schema: schema, authority: authority)
                }
                await gate.release()
                return result
            } catch {
                if case .bindSigningKey = change, let authority = storeAuthority, let context = writerContext {
                    try? await refreshAccountImportAdmission(context: context, schema: schema, authority: authority)
                }
                await gate.release()
                throw error
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func refreshAccountImportAdmission(
        context: NSManagedObjectContext, schema: StoreSchema, authority: StoreMigrationAuthority
    ) async throws {
        let gate = PrivateStoreProcessGate.shared
        let installation = installationID
        do {
            let security = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                let rows = try Self.readRecoveryRows(schema: schema, installationID: installation, revision: revision, in: context)
                return (rows.identities, rows.revokedSigningKeys)
            }
            await gate.restoreReservations(for: installation, authority: authority, identities: security.0,
                                           revokedSigningKeys: security.1)
        } catch {
            await gate.suspendReservations(for: installation)
            throw error
        }
    }

    private static func applyAccountImportChange(
        _ change: AccountImportChange, next: UInt64, rows: RecoveryRows
    ) throws -> AccountImportRecord {
        func exact(_ reference: PendingAccountImportReference) throws -> AccountImportRecord {
            guard let row = rows.accountImports[reference.transferID], row.reference == reference else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
            }
            return row
        }

        switch change {
        case .reserve(var requested):
            guard requested.revision == 0, requested.phase == .preparing, requested.publication == nil,
                  requested.retainedUntil > Date(),
                  let physical = RecoveryPhysicalResourceIdentity.from(requested.material) else {
                throw AccountRepositoryFailure.make(.invalidInput, operation: requested.operation, scope: requested.scope)
            }
            guard rows.accountImports[requested.transferID] == nil,
                  !rows.inventoryIdentities.contains(where: { $0.conflicts(with: physical) }),
                  !rows.accountImportDecisionIDs.contains(requested.decisionID),
                  !rows.accountImports.values.contains(where: {
                      $0.operation.operationID == requested.operation.operationID
                          || (($0.phase == .preparing || $0.phase == .pending)
                              && ($0.scope.accountID == requested.scope.accountID || $0.digest == requested.digest))
                  }) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: requested.operation, scope: requested.scope)
            }
            try validateRecoveryAdmission(RecoveryOwnerReferenceIndex(references: [physical]),
                                          reservations: rows.identities, operation: requested.operation, scope: requested.scope)
            requested.revision = next
            return requested
        case .confirm(let reference, let receipt):
            var row = try exact(reference)
            guard row.phase == .preparing, row.retainedUntil > Date(),
                  receipt.operation == row.operation, receipt.owner == .accountTransfer,
                  receipt.scope == row.scope, receipt.generations == row.generations,
                  receipt.certainty == .confirmed, receipt.outcome == .stored(row.material) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: row.operation, scope: row.scope)
            }
            row.phase = .pending
            row.revision = next
            return row
        case .bindSigningKey(let reference, let key):
            var row = try exact(reference)
            guard row.phase == .pending, row.retainedUntil > Date(),
                  let physical = RecoveryPhysicalResourceIdentity.from(key),
                  physical.family == .signingKeys else {
                throw AccountRepositoryFailure.make(.userRejected, operation: row.operation, scope: row.scope)
            }
            if row.stagedSigningKey == key { return row }
            guard row.stagedSigningKey == nil,
                  !rows.bindings.contains(where: { $0.conflicts(with: physical) }),
                  !rows.revokedSigningKeys.contains(where: { $0.conflicts(with: physical) }) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: row.operation, scope: row.scope)
            }
            try validateRecoveryAdmission(RecoveryOwnerReferenceIndex(references: [physical]),
                                          reservations: rows.identities, operation: row.operation, scope: row.scope)
            row.stagedSigningKey = key
            row.revision = next
            return row
        case .cancel(let reference):
            var row = try exact(reference)
            if row.phase == .cancelled { return row }
            guard row.phase != .published else {
                throw AccountRepositoryFailure.make(.userRejected, operation: row.operation, scope: row.scope)
            }
            row.phase = .cancelled
            row.revision = next
            return row
        }
    }

    private static func writeAccountImport(_ record: AccountImportRecord, in context: NSManagedObjectContext) throws {
        try record.validate(maximumRevision: record.revision)
        try writeJournalRecoveryRecord(
            record, kind: .accountImport, key: record.key, scope: record.scope,
            generations: record.generations, operation: record.operation, revision: record.revision, context: context
        )
    }

    private static func requirePendingAccountImport(
        admission: AccountImportAdmission, promotion: TransferPromotion, maximumRevision: UInt64,
        in context: NSManagedObjectContext
    ) throws -> AccountImportRecord {
        let candidate = admission.candidate
        let key = RecoveryRecordCodec.key(kind: .accountImport, identity: "\(candidate.scope.installationID.rawValue):\(candidate.transferID)")
        guard let row = try fetchJournalRecoveryRecord(
            AccountImportRecord.self, kind: .accountImport, key: key, scope: candidate.scope,
            generations: candidate.generations, operation: candidate.operation, maximumRevision: maximumRevision,
            context: context
        ), row.phase == .pending, row.reference == candidate, row.retainedUntil > Date(),
              row.decisionID != admission.destinationDecision,
              row.material == promotion.account.stagedMaterial,
              row.claimedIdentity == nil || row.claimedIdentity == AccountImportRecord.IdentityClaim(admission.authenticatedIdentity.claim),
              row.stagedSigningKey == promotion.identity.stagedKey,
              row.provider == admission.provider,
              promotion.provider.source.scope.installationID == row.scope.installationID,
              promotion.provider.source.scope.owner == .loginAttempt(row.operation.attemptID),
              promotion.provider.source.scope.revision == row.provider else {
            throw AccountRepositoryFailure.make(.userRejected, operation: candidate.operation, scope: candidate.scope)
        }
        if let team = admission.authenticatedScope.teamID {
            let association = AccountTeamKey(accountID: admission.authenticatedScope.accountID, appleTeamID: team)
            guard promotion.account.memberships.contains(where: { $0.reference.accountTeam == association }),
                  promotion.identity.signingKey.accountTeam == association,
                  promotion.identity.keyOwner == .team(association) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: candidate.operation, scope: candidate.scope)
            }
        } else {
            guard promotion.identity.signingKey.accountTeam == nil,
                  promotion.identity.keyOwner == .account(admission.authenticatedScope.accountID) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: candidate.operation, scope: candidate.scope)
            }
        }
        return row
    }
}

extension PrivateStore {
    /// Reads a target's own durable lineage at the installation checkpoint before
    /// M03 authenticates. Admission and the save independently compare the same rows.
    func accountSelectionRow(
        _ accountID: AccountID, at checkpoint: ConfigurationGenerationCheckpoint
    ) async throws -> (record: AccountRecord, binding: AccountSelectionRow)? {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let (schema, context) = try configurationGenerationWriter()
            let installation = installationID
            let row = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                guard revision == checkpoint.storeRevision.value,
                      schema.version >= Self.accountSelectionWriterSchemaVersion else {
                    throw AccountRepositoryFailure.make(.staleGeneration)
                }
                return try Self.readAccountSelectionRow(accountID, installation: installation, schema: schema, in: context)
            }
            await gate.release()
            return row
        } catch {
            await gate.release()
            throw error
        }
    }

    /// The receipt vocabulary is already keyed by attempt. Read past local attempts
    /// without changing the last selected account or inventing a second journal.
    func accountGenerationReceipt(_ operation: OperationIdentity) async throws -> ConfigurationGenerationReceipt? {
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        do {
            let (schema, context) = try configurationGenerationWriter()
            let installation = installationID
            let receipt = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                return try ConfigurationGenerationAdmissionStorage.receipt(
                    of: operation.attemptID, schema: schema, installation: installation,
                    maximumRevision: revision, in: context
                )
            }
            await gate.release()
            guard let receipt, receipt.intent.registration.owner == .accounts,
                  receipt.intent.mutationOperation == operation else { return nil }
            return receipt
        } catch {
            await gate.release()
            throw error
        }
    }

    static func accountSelectionCommitFingerprint(
        _ batch: OwnerMutationBatch, expected: StoreRevision, schema: StoreSchema
    ) throws -> String {
        let encoded = try PrivateOwnerMutationCodec.encode(batch)
        return try PrivateCommitIdentityBuilder.make(batch: batch, expectedRevision: expected,
                                                     schema: schema, encodedBatch: encoded).mutationDigest
    }

    static func accountAuthenticationFingerprint(_ session: AuthenticationSessionRecord) throws -> String {
        PrivatePersistenceKey.fingerprint(try PrivateOwnerRecordCodec.encode(.session(session)).data)
    }

    private struct AccountSelectionHistoricalRow {
        let record: OwnerStoreRecord
        let scope: Scope
        let generations: ContextGenerations
        let scopedRevision: UInt64
        let fingerprint: String

        func selectionBinding(_ account: AccountRecord) -> AccountSelectionRow {
            AccountSelectionRow(scope: scope, generations: generations, accountRevision: account.reference.revision.rawValue,
                                scopedRevision: scopedRevision, fingerprint: fingerprint)
        }
    }

    private static func accountSelectionHistoricalRow(
        _ row: NSManagedObject, key: StoreRecordKey, installation: InstallationID,
        schema: StoreSchema, in context: NSManagedObjectContext
    ) throws -> AccountSelectionHistoricalRow {
        guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.accounts),
              row.value(forKey: "keyFingerprint") as? String == (try PrivatePersistenceKey.record(key)),
              let scopeBytes = row.value(forKey: "scopeData") as? Data,
              let generationBytes = row.value(forKey: "generationsData") as? Data,
              let type = row.value(forKey: "recordTypeCode") as? Int16,
              let version = row.value(forKey: "codecVersion") as? Int64,
              let operationBytes = row.value(forKey: "operationData") as? Data,
              let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumEncodedRecordBytes,
              let revision = parseRevision(row.value(forKey: "recordRevision")), revision > 0 else {
            throw AccountRepositoryFailure.make(.integrityFailure)
        }
        let scope = try PrivatePersistenceKey.decode(Scope.self, from: scopeBytes)
        let generations = try PrivatePersistenceKey.decode(ContextGenerations.self, from: generationBytes)
        let operation = try PrivatePersistenceKey.decode(OperationIdentity.self, from: operationBytes)
        let record = try PrivateOwnerRecordCodec.decode(typeCode: type, version: version, payload: payload)
        guard scope.installationID == installation, record.key == key, record.owner == .accounts,
              try PrivatePersistenceKey.encode(scope) == scopeBytes,
              try PrivatePersistenceKey.encode(generations) == generationBytes else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let scopedRevision = try currentRevision(for: PrivatePersistenceKey.scope(scope, generations: generations),
            scopeBytes: scopeBytes, generationsBytes: generationBytes, schema: schema, in: context)
        guard revision <= scopedRevision else { throw AccountRepositoryFailure.make(.integrityFailure, scope: scope) }
        try record.validate(owner: .accounts, operation: operation, scope: scope, generations: generations)
        return AccountSelectionHistoricalRow(record: record, scope: scope, generations: generations,
                                            scopedRevision: scopedRevision, fingerprint: PrivatePersistenceKey.fingerprint(payload))
    }

    private static func readAccountSelectionRow(
        _ id: AccountID, installation: InstallationID, schema: StoreSchema, in context: NSManagedObjectContext
    ) throws -> (record: AccountRecord, binding: AccountSelectionRow)? {
        let key = StoreRecordKey.account(id)
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "keyFingerprint == %@", try PrivatePersistenceKey.record(key))
        request.fetchLimit = 2
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw AccountRepositoryFailure.make(.integrityFailure) }
        guard let row = rows.first else { return nil }
        let value = try accountSelectionHistoricalRow(row, key: key, installation: installation, schema: schema, in: context)
        guard case .account(let account) = value.record else { throw AccountRepositoryFailure.make(.integrityFailure) }
        return (account, value.selectionBinding(account))
    }

    private static func validateAccountSelectionRows(
        _ intent: ConfigurationGenerationIntent, schema: StoreSchema, in context: NSManagedObjectContext
    ) throws -> AccountRecord? {
        guard let selection = intent.accountSelection else { return nil }
        let installation = intent.previous.scope.installationID
        let sourceID = selection.source?.scope.accountID
        let source = try sourceID.flatMap { try readAccountSelectionRow($0, installation: installation, schema: schema, in: context) }
        guard source?.binding == selection.source else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: intent.operation, scope: intent.previous.scope)
        }
        if selection.kind == .unselect { return source?.record }
        let subjectID = selection.kind == .select ? intent.proposed.scope.accountID : selection.subject?.scope.accountID
        guard let subjectID, subjectID != sourceID else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: intent.operation, scope: intent.proposed.scope)
        }
        let subject = try readAccountSelectionRow(subjectID, installation: installation, schema: schema, in: context)
        guard subject?.binding == selection.subject else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: intent.operation, scope: intent.proposed.scope)
        }
        return subject?.record
    }

    private static func validateAccountSelectionMutation(
        _ intent: ConfigurationGenerationIntent, batch: OwnerMutationBatch, schema: StoreSchema,
        in context: NSManagedObjectContext
    ) throws {
        guard let selection = intent.accountSelection, case .ownerChanges(let plan) = batch else {
            throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
        }
        let previous = try validateAccountSelectionRows(intent, schema: schema, in: context)
        let accounts = plan.mutations.compactMap { mutation -> AccountRecord? in
            if case .upsert(.account(let record)) = mutation { return record }
            return nil
        }
        guard accounts.count == 1, let account = accounts.first else {
            throw AccountRepositoryFailure.make(.invalidInput, operation: batch.operation, scope: batch.scope)
        }
        switch selection.kind {
        case .unselect:
            guard plan.mutations.count == 1, let previous, let generation = plan.generations.account,
                  account == (try previous.signedOut(in: generation)) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        case .retireInactive:
            guard plan.mutations.count == 1, let previous, account == (try previous.advancingAccountReference()) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
        case .select:
            let sessions = plan.mutations.compactMap { mutation -> AuthenticationSessionRecord? in
                if case .upsert(.session(let record)) = mutation { return record }
                return nil
            }
            let onlyDestinationUpserts = plan.mutations.allSatisfy {
                switch $0 {
                case .upsert(.account), .upsert(.session), .upsert(.teamMembership): true
                default: false
                }
            }
            guard onlyDestinationUpserts, sessions.count == 1, let session = sessions.first,
                  account.status == .verified, account.verifiedIdentity == session.verifiedIdentity,
                  try accountAuthenticationFingerprint(session) == selection.authenticationFingerprint,
                  account.selectedMembership?.accountTeam.appleTeamID == batch.scope.teamID else {
                throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            if case .known(let expiry) = session.expiryEvidence, expiry <= Date() {
                throw AccountRepositoryFailure.make(.deadlineExceeded, operation: batch.operation, scope: batch.scope)
            }
            if let selected = account.selectedMembership {
                guard plan.mutations.contains(where: {
                    if case .upsert(.teamMembership(let member)) = $0 { return member.reference == selected }
                    return false
                }) else {
                    throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                }
            }
        }
    }
}

extension PrivateStore {
    /// M03 reads the durable owner CAS witness through the same writer. Neither an
    /// accepted login callback nor a reconstructed value can manufacture this receipt.
    func accountGenerationReadback(_ intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        guard intent.registration.owner == .accounts, intent.localAccountCAS == true else { return .unavailable }
        let checkpoint = try await configurationGenerationCheckpoint()
        if let receipt = checkpoint.committedReceipts.first(where: { $0.intent == intent }),
           let witness = receipt.ownerCommit {
            return try .committed(intentDigest: intent.digest(), state: intent.proposed, witness: witness,
                                  observationDigest: receipt.observationDigest)
        }
        let previous = try checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts }?.intent.proposed
            ?? ConfigurationGenerationOwnerState(scope: Scope(installationID: installationID),
                                                generations: ContextGenerations(), ownerRevision: 0)
        guard previous == intent.previous else { return .unavailable }
        let digest = try intent.digest()
        if let pending = checkpoint.state.pending {
            guard pending.intent == intent else { return .unavailable }
            if let witness = pending.ownerCommit {
                guard intent.containsMutationScope(witness.scope, witness.generations) else { return .partial }
                let observation = PrivatePersistenceKey.fingerprint(try PrivatePersistenceKey.encode(witness))
                return .committed(intentDigest: digest, state: intent.proposed, witness: witness, observationDigest: observation)
            }
        }
        // A local-account intent cannot dispatch external work. A successful owner
        // transaction and its witness share one save, so this exact read proves no save.
        let observation = PrivatePersistenceKey.fingerprint(try PrivatePersistenceKey.encode(previous))
        return .notStarted(intentDigest: digest, state: previous, observationDigest: observation)
    }
}

private extension PrivateStore {
    static func legacyUnverifiedAccount(
        _ id: AccountID, installation: InstallationID, in context: NSManagedObjectContext
    ) throws -> Bool {
        let key = try PrivatePersistenceKey.record(.account(id))
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "keyFingerprint == %@", key)
        request.fetchLimit = 2
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw AccountRepositoryFailure.make(.integrityFailure) }
        guard let row = rows.first else { return false }
        guard row.value(forKey: "ownerCode") as? Int16 == PrivatePersistenceKey.ownerCode(.accounts),
              let code = row.value(forKey: "recordTypeCode") as? Int16,
              let version = row.value(forKey: "codecVersion") as? Int64,
              let payload = row.value(forKey: "payload") as? Data, payload.count <= maximumEncodedRecordBytes,
              case .account(let value) = try PrivateOwnerRecordCodec.decode(typeCode: code, version: version, payload: payload),
              value.reference.accountID == id, value.installationID == installation else {
            throw AccountRepositoryFailure.make(.integrityFailure)
        }
        return value.status == .unverified || value.verifiedIdentity == nil
    }

    /// Natural keys and stable account proof are checked in the writer, including
    /// simultaneous admissions and records in other generation or team scopes.
    static func validateAccountChanges(
        _ changes: [PrivateEncodedMutation], batch: OwnerMutationBatch, in context: NSManagedObjectContext
    ) throws {
        let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
        request.predicate = NSPredicate(format: "ownerCode == %d", PrivatePersistenceKey.ownerCode(.accounts))
        request.fetchLimit = maximumConfigurationRows + 1
        let rows = try context.fetch(request)
        guard rows.count <= maximumConfigurationRows else {
            throw AccountRepositoryFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        var values: [StoreRecordKey: OwnerStoreRecord] = [:]
        for row in rows {
            guard let type = row.value(forKey: "recordTypeCode") as? Int16,
                  let version = row.value(forKey: "codecVersion") as? Int64,
                  let payload = row.value(forKey: "payload") as? Data,
                  let fingerprint = row.value(forKey: "keyFingerprint") as? String else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
            }
            let record = try PrivateOwnerRecordCodec.decode(typeCode: type, version: version, payload: payload)
            guard record.owner == .accounts, try PrivatePersistenceKey.record(record.key) == fingerprint,
                  values.updateValue(record, forKey: record.key) == nil else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
            }
        }
        var proposed = values
        var affectedAccounts = Set<AccountID>()
        for change in changes where change.key.owner == .accounts {
            switch change.key {
            case .account(let id): affectedAccounts.insert(id)
            case .teamMembership, .session:
                if let account = batch.scope.accountID { affectedAccounts.insert(account) }
            default:
                throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
            }
            switch change.action {
            case .upsert(let encoded):
                let record = try PrivateOwnerRecordCodec.decode(
                    typeCode: encoded.recordTypeCode, version: encoded.version, payload: encoded.data
                )
                guard record.key == change.key else {
                    throw AccountRepositoryFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
                }
                let previous = values[change.key]
                switch (record, previous) {
                case (.account(let replacement), .account(let original)?):
                    guard replacement.verifiedIdentity != nil,
                          replacement.verifiedIdentity == original.verifiedIdentity,
                          replacement.status != .unverified,
                          isSuccessor(replacement.reference.revision.rawValue, of: original.reference.revision.rawValue) else {
                        throw AccountRepositoryFailure.make(.conflictingIdentity, operation: batch.operation, scope: batch.scope)
                    }
                case (.account(let replacement), nil):
                    guard replacement.verifiedIdentity != nil, replacement.status != .unverified,
                          replacement.reference.revision.rawValue == 1 else {
                        throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                    }
                case (.teamMembership(let replacement), .teamMembership(let original)?):
                    guard replacement.reference.accountTeam == original.reference.accountTeam,
                          isSuccessor(replacement.reference.revision.rawValue, of: original.reference.revision.rawValue) else {
                        throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                    }
                case (.teamMembership(let replacement), nil):
                    guard replacement.reference.revision.rawValue == 1 else {
                        throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                    }
                case (.session(let replacement), .session(let original)?):
                    guard replacement.reference == original.reference, replacement.verifiedIdentity == original.verifiedIdentity,
                          replacement.credentialReference == original.credentialReference else {
                        throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                    }
                case (.session, nil):
                    break
                default:
                    throw AccountRepositoryFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
                }
                proposed[record.key] = record
            case .remove:
                if case .account(let record)? = proposed[change.key] {
                    guard record.status == .signedOut, record.credentialReference == nil else {
                        throw AccountRepositoryFailure.make(.userRejected, operation: batch.operation, scope: batch.scope)
                    }
                }
                proposed.removeValue(forKey: change.key)
            }
        }

        var identities = Set<VerifiedAppleAccountIdentity>()
        var teams = Set<AccountTeamKey>()
        for record in proposed.values {
            switch record {
            case .account(let value):
                if let identity = value.verifiedIdentity, !identities.insert(identity).inserted {
                    throw AccountRepositoryFailure.make(.duplicateIdentity, operation: batch.operation, scope: batch.scope)
                }
                if affectedAccounts.contains(value.reference.accountID), let selected = value.selectedMembership {
                    guard case .teamMembership(let member)? = proposed[.teamMembership(selected.membershipID)],
                          member.reference == selected else {
                        throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                    }
                }
            case .teamMembership(let membership):
                let team = membership.reference.accountTeam
                guard affectedAccounts.contains(team.accountID) else { continue }
                guard teams.insert(team).inserted,
                      case .account(let account)? = proposed[.account(team.accountID)], account.verifiedIdentity != nil else {
                    throw AccountRepositoryFailure.make(.conflictingIdentity, operation: batch.operation, scope: batch.scope)
                }
            case .session(let session):
                guard affectedAccounts.contains(session.reference.accountID) else { continue }
                guard case .account(let account)? = proposed[.account(session.reference.accountID)],
                      account.verifiedIdentity == session.verifiedIdentity,
                      account.reference.generation.rawValue >= session.reference.accountGeneration.rawValue else {
                    throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
                }
            default:
                throw AccountRepositoryFailure.make(.integrityFailure, operation: batch.operation, scope: batch.scope)
            }
        }
    }

    static func isSuccessor(_ value: UInt64, of previous: UInt64) -> Bool {
        let (next, overflow) = previous.addingReportingOverflow(1)
        return !overflow && value == next
    }
}

extension PrivateStore {
    /// M03 enumerates record-derived links at the exact installation revision.
    /// A legacy row without its write-derived binding keeps coverage incomplete.
    func accountCredentialInventory(
        _ partition: RecoveryPartition, view: ResourceRecoveryView, schema: StoreSchema
    ) async throws -> (entries: [RecoveryOwnerReference], incomplete: Bool) {
        try view.validate(at: clock.now())
        try view.revision.validate(schema: schema, scope: Scope(installationID: installationID), generations: ContextGenerations())
        guard partition.family == .accountCredentials, partition.storage == .vault,
              partition.scope.accountID != nil else {
            throw AccountRepositoryFailure.make(.invalidInput, scope: partition.scope)
        }
        let gate = PrivateStoreProcessGate.shared
        await gate.acquire()
        let result: (entries: [RecoveryOwnerReference], incomplete: Bool)
        do {
            let context = try accountImportWriter(scope: partition.scope, schema: schema)
            let installation = installationID
            let namespace = try ScopedVault.recoveryNamespaceDigestForUnnamespacedReference()
            result = try await context.perform {
                context.refreshAllObjects()
                let revision = try Self.storeMetadataRevision(schema: schema, installationID: installation, in: context)
                guard revision == view.revision.value else {
                    throw AccountRepositoryFailure.make(.staleGeneration, scope: partition.scope)
                }
                let recovery = try Self.readRecoveryRows(schema: schema, installationID: installation, revision: revision, in: context)
                let bindings = recovery.ownerBindings.filter {
                    $0.holder == .accounts && $0.identity.family == .accountCredentials && $0.identity.scope == partition.scope
                }
                let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
                request.predicate = NSPredicate(format: "ownerCode == %d", PrivatePersistenceKey.ownerCode(.accounts))
                request.fetchLimit = Self.maximumConfigurationRows + 1
                let rows = try context.fetch(request)
                guard rows.count <= Self.maximumConfigurationRows else { return ([], true) }
                var matched = Set<RecoveryBindingPayload>()
                var entries: [RecoveryOwnerReference] = []
                var incomplete = false
                for row in rows {
                    let result = try Self.accountCredentialReference(row, schema: schema, partition: partition,
                                                                    namespace: namespace, bindings: bindings)
                    if let reference = result.reference { entries.append(reference) }
                    if let link = result.binding { matched.insert(link) }
                    incomplete = incomplete || result.incomplete
                }
                return (entries, incomplete || matched.count != bindings.count)
            }
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        try view.validate(at: clock.now())
        if Task.isCancelled { throw AccountRepositoryFailure.make(.cancelled, scope: partition.scope) }
        return result
    }

    private static func accountCredentialReference(
        _ row: NSManagedObject, schema: StoreSchema, partition: RecoveryPartition, namespace: ByStoreDomain.SHA256Digest,
        bindings: [RecoveryBindingPayload]
    ) throws -> (reference: RecoveryOwnerReference?, binding: RecoveryBindingPayload?, incomplete: Bool) {
        guard let scopeData = row.value(forKey: "scopeData") as? Data,
              let scope = try? PrivatePersistenceKey.decode(Scope.self, from: scopeData) else { return (nil, nil, true) }
        guard scope.accountID == partition.scope.accountID, scope.installationID == partition.scope.installationID else {
            return (nil, nil, false)
        }
        guard let type = row.value(forKey: "recordTypeCode") as? Int16,
              let version = row.value(forKey: "codecVersion") as? Int64,
              let payload = row.value(forKey: "payload") as? Data,
              let record = try? PrivateOwnerRecordCodec.decode(typeCode: type, version: version, payload: payload),
              let generationsData = row.value(forKey: "generationsData") as? Data,
              let generations = try? PrivatePersistenceKey.decode(ContextGenerations.self, from: generationsData),
              let operationData = row.value(forKey: "operationData") as? Data,
              let operation = try? PrivatePersistenceKey.decode(OperationIdentity.self, from: operationData),
              let revision = parseRevision(row.value(forKey: "recordRevision")),
              let key = row.value(forKey: "keyFingerprint") as? String,
              try PrivatePersistenceKey.record(record.key) == key else { return (nil, nil, true) }
        try record.validate(owner: .accounts, operation: operation, scope: scope, generations: generations)
        let token: SecretRef?
        let source: RecoveryOwnerReference.Source
        switch record {
        case .account(let value):
            if value.status == .unverified { return (nil, nil, true) }
            token = value.credentialReference
            source = .committed(record.key)
        case .session(let value):
            token = value.credentialReference
            // A restore descriptor holds material for M03 revalidation, including
            // suspended sessions. It never grants a current lease.
            source = .retained(record.key)
        case .teamMembership:
            return (nil, nil, false)
        default:
            return (nil, nil, true)
        }
        guard let token, token.scope == partition.scope else { return (nil, nil, false) }
        let matches = bindings.filter {
            $0.sourceRecordDigest == key && $0.sourceRevision == revision && $0.operation == operation
                && $0.identity == RecoveryPhysicalResourceIdentity.from(token)
        }
        guard matches.count == 1, let binding = matches.first else { return (nil, nil, true) }
        let ref = try RecoveryOwnerReference(
            resource: RecoveryResource(partition: partition, reference: .vault(token, namespaceDigest: namespace)),
            holder: .accounts, source: source,
            committedRevision: StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
                                             scope: scope, generations: generations, value: revision)
        )
        return (ref, binding, false)
    }
}
