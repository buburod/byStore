@_spi(ProtectedOwnerStaging) import ByStoreDomain
import CryptoKit
import Darwin
import Dispatch
import Foundation

/// Owner adapters lend bytes only for this synchronous callback. They resolve typed references
/// inside their own boundary; filesystem paths never cross the Domain API.
public protocol ProtectedFileSourceAccess: Sendable {
    func withProtectedFileSource(
        _ source: ProtectedFileSource,
        authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws
}

/// A composition-owned protected recipient transport. It supplies a fixed binding, not an
/// authorization decision. M06 admits each operation separately. No default transport is
/// installed, and a picker URL or caller-provided identifier cannot register one.
public struct ProtectedIdentityRecipientBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rootID: UUID
    public let destination: ExportProtection.Destination
    public let recipientID: UUID
    public let purpose: IdentityProtectedTransferPurpose
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(rootID: UUID, destination: ExportProtection.Destination, recipientID: UUID,
                scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline,
                purpose: IdentityProtectedTransferPurpose = .portableExport) {
        self.rootID = rootID; self.destination = destination; self.recipientID = recipientID
        self.purpose = purpose
        self.scope = scope; self.generations = generations; self.deadline = deadline
    }
    public var description: String { "ProtectedIdentityRecipientBinding(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProtectedIdentityDelivery: Sendable {
    case confirmed
    case rejected(Failure)
    case partial(Failure)
    case unknown(Failure)
}

public protocol ProtectedIdentityRecipient: Sendable {
    var binding: ProtectedIdentityRecipientBinding { get }
    /// Compositions must explicitly admit each supported purpose.
    func binding(for purpose: IdentityProtectedTransferPurpose) -> ProtectedIdentityRecipientBinding?
    /// The callback is the irreversible boundary. A thrown error after entry is unknown.
    func deliver(_ bytes: UnsafeRawBufferPointer, request: IdentityProtectedDestinationRequest) throws -> ProtectedIdentityDelivery
}

public extension ProtectedIdentityRecipient {
    func binding(for purpose: IdentityProtectedTransferPurpose) -> ProtectedIdentityRecipientBinding? {
        let current = binding
        return current.purpose == purpose ? current : nil
    }
}

/// Process-local one-claim gate shared with ScopedVault. A process restart invalidates claims.
public final class ProtectedFileExportLeaseRegistry: VaultExportLeaseAccess, @unchecked Sendable {
    private enum State {
        case claimed(ExportLease)
        case borrowed(ExportLease)
        case revoked(ExportLease)
        case revokedBorrowed(ExportLease)
        case spent(ExportLease)
    }

    private let lock = NSLock()
    private let clock: any MonotonicClock
    private let maximumClaims: Int
    private var states: [UUID: State] = [:]
    private var order: [UUID] = []
    private var outputClaims: [UUID: UUID] = [:]
    private var epoch: UInt64 = 0

    public init(clock: any MonotonicClock = ProtectedFileSystemClock(), maximumClaims: Int = 512) {
        self.clock = clock
        self.maximumClaims = max(1, min(maximumClaims, 4_096))
    }

    public func claim(_ lease: ExportLease, authorization: VaultScope, at now: MonotonicInstant) throws {
        try VaultCommand.export(lease).validate(authorization: authorization, at: now)
        lock.lock()
        defer { lock.unlock() }
        prune(at: now)
        guard states[lease.id] == nil, outputClaims[lease.stagedOutputID] == nil else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
        guard states.count < maximumClaims else {
            throw ProtectedFileFailure.make(.unavailable, operation: lease.operation, scope: lease.scope)
        }
        states[lease.id] = .claimed(lease)
        outputClaims[lease.stagedOutputID] = lease.id
        order.append(lease.id)
        epoch &+= 1
    }

    /// Revokes a claimed handoff for its authorized owner. A borrow already in progress drains,
    /// while the output remains unavailable for reissue until the revoked lease expires.
    public func revoke(_ lease: ExportLease, authorization: VaultScope, at now: MonotonicInstant) throws {
        try VaultCommand.export(lease).validate(authorization: authorization, at: now)
        lock.lock()
        defer { lock.unlock() }
        prune(at: now)
        guard let state = states[lease.id], Self.lease(in: state) == lease else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
        switch state {
        case .claimed:
            states[lease.id] = .revoked(lease)
            epoch &+= 1
        case .borrowed:
            states[lease.id] = .revokedBorrowed(lease)
            epoch &+= 1
        case .revoked, .revokedBorrowed:
            return
        case .spent:
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
    }

    fileprivate func beginBorrow(_ lease: ExportLease, at now: MonotonicInstant) throws {
        lock.lock()
        defer { lock.unlock() }
        prune(at: now)
        guard case .claimed(let stored) = states[lease.id], stored == lease,
              !lease.deadline.isExpired(at: now) else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
        states[lease.id] = .borrowed(lease)
        epoch &+= 1
    }

    /// Readback may outlive a revocation. Check the same claimed lease immediately before
    /// entering an irreversible recipient, while the existing borrow is still held.
    fileprivate func validateBorrow(_ lease: ExportLease, at now: MonotonicInstant) throws {
        lock.lock()
        defer { lock.unlock() }
        guard case .borrowed(let stored) = states[lease.id], stored == lease,
              !lease.deadline.isExpired(at: now) else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
    }

    fileprivate func finishBorrow(_ lease: ExportLease) {
        lock.lock()
        defer { lock.unlock() }
        guard let state = states[lease.id], Self.lease(in: state) == lease else { return }
        switch state {
        case .borrowed:
            states[lease.id] = .spent(lease)
            epoch &+= 1
        case .revokedBorrowed:
            states[lease.id] = .revoked(lease)
            epoch &+= 1
        case .claimed, .revoked, .spent:
            return
        }
    }

    private func prune(at now: MonotonicInstant) {
        let countBefore = states.count
        for id in order {
            guard let state = states[id] else { continue }
            switch state {
            case .claimed(let lease) where lease.deadline.isExpired(at: now):
                states.removeValue(forKey: id)
                outputClaims.removeValue(forKey: lease.stagedOutputID)
            case .revoked(let lease) where lease.deadline.isExpired(at: now):
                states.removeValue(forKey: id)
                outputClaims.removeValue(forKey: lease.stagedOutputID)
            case .spent(let lease) where lease.deadline.isExpired(at: now):
                states.removeValue(forKey: id)
                outputClaims.removeValue(forKey: lease.stagedOutputID)
            default:
                break
            }
        }
        order.removeAll { states[$0] == nil }
        if states.count != countBefore { epoch &+= 1 }
    }

    /// A bounded, metadata-only lease observation for protected-file recovery. The epoch
    /// changes whenever claim, borrow, revocation, completion or expiry changes the live set.
    fileprivate func recoverySnapshot(at now: MonotonicInstant) -> (epoch: UInt64, activeOutputIDs: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        prune(at: now)
        let active = Set(states.values.compactMap { state -> UUID? in
            switch state {
            case .claimed(let lease), .borrowed(let lease), .revokedBorrowed(let lease): lease.stagedOutputID
            case .revoked, .spent: nil
            }
        })
        return (epoch, active)
    }

    private static func lease(in state: State) -> ExportLease {
        switch state {
        case .claimed(let lease), .borrowed(let lease), .revoked(let lease),
             .revokedBorrowed(let lease), .spent(let lease):
            lease
        }
    }
}

private struct ProtectedFileInventoryPhysicalIdentity: Hashable {
    let device: UInt64
    let inode: UInt64
}

private struct ProtectedFileInventorySnapshot {
    let entries: [RecoveryStorageEntry]
    let issue: RecoveryInventoryIssue?
    let fingerprint: String
    let inventoryRevision: UInt64
    let storageEpoch: UInt64
    let readLeaseEpoch: UInt64
    let exportLeaseEpoch: UInt64
    let protectionEpoch: UInt64
}

private struct ProtectedFileCleanupReadbackMaterial: Codable, Sendable {
    let version: Int
    let file: ProtectedFileReference
    let attempt: OperationIdentity
    let receiptID: UUID
    let markerDigest: String
    let state: String
}

struct ProtectedFileCleanupEpochs: Equatable, Sendable {
    let storage: UInt64
    let readLease: UInt64
    let exportLease: UInt64
    let protection: UInt64
}

private struct ProtectedFileInventoryScan {
    let query: RecoveryInventoryQuery
    var entries: [RecoveryStorageEntry]
    let fingerprint: String
    let inventoryRevision: UInt64
    let storageEpoch: UInt64
    let readLeaseEpoch: UInt64
    let exportLeaseEpoch: UInt64
    let protectionEpoch: UInt64
    var emittedCount: UInt64 = 0
    var currentCursorID: UUID?
    var cachedInputCursorID: UUID?
    var cachedInputScannedCount: UInt64?
    var cachedPage: RecoveryInventoryPage<RecoveryStorageEntry>?
    var initialPage: RecoveryInventoryPage<RecoveryStorageEntry>?
    var exhausted = false
    var invalidated = false
}

private struct ProtectedFileInventoryRegistry {
    var scans: [UUID: ProtectedFileInventoryScan] = [:]
    var scanOrder: [UUID] = []
    var cursorToScan: [UUID: UUID] = [:]
    var initialQueryToScan: [RecoveryInventoryQuery: UUID] = [:]

    mutating func retain(_ scan: ProtectedFileInventoryScan, for id: UUID) {
        scans[id] = scan
        scanOrder.append(id)
    }

    mutating func invalidate(
        _ scan: inout ProtectedFileInventoryScan,
        id: UUID,
        preservingRetryCursor cursor: RecoveryInventoryCursor?,
        with page: RecoveryInventoryPage<RecoveryStorageEntry>
    ) {
        scan.invalidated = true
        scan.entries.removeAll(keepingCapacity: false)
        scan.currentCursorID = nil
        scan.initialPage = page
        if let cursor {
            scan.cachedInputCursorID = cursor.id
            scan.cachedInputScannedCount = cursor.scannedCount
            scan.cachedPage = page
        } else {
            scan.cachedInputCursorID = nil
            scan.cachedInputScannedCount = nil
            scan.cachedPage = nil
        }
        cursorToScan = cursorToScan.filter { $0.value != id || $0.key == cursor?.id }
        scans[id] = scan
    }

    mutating func evictOldestTerminal() -> Bool {
        guard let id = scanOrder.first(where: {
                  guard let scan = scans[$0] else { return false }
                  return scan.exhausted || scan.invalidated
              }),
              let scan = scans.removeValue(forKey: id) else { return false }
        scanOrder.removeAll { $0 == id }
        cursorToScan = cursorToScan.filter { $0.value != id }
        if initialQueryToScan[scan.query] == id { initialQueryToScan.removeValue(forKey: scan.query) }
        return true
    }
}

private struct ProtectedFileInventoryAccumulator {
    var entries: [RecoveryStorageEntry] = []
    var issue: RecoveryInventoryIssue?
    var remainingWork = 8_192
    var transcript: [String] = []
    var rootIdentities: [ProtectedFileInventoryPhysicalIdentity: String] = [:]
    var dataIdentities: [ProtectedFileInventoryPhysicalIdentity: String] = [:]
    var resourceIdentities: [String: RecoveryPhysicalResourceIdentity] = [:]
    var observedBindingIdentities: Set<String> = []
    var deadline: MonotonicDeadline?
    var scope: Scope?

    mutating func record(_ candidate: RecoveryInventoryIssue) {
        guard let current = issue else { issue = candidate; return }
        func priority(_ value: RecoveryInventoryIssue) -> Int {
            switch value {
            case .stale, .conflicting, .corrupt, .locked, .accessDenied: 5
            case .unknownOwner, .unavailable: 4
            case .partial, .unsupportedFamily: 3
            }
        }
        if priority(candidate) > priority(current) { issue = candidate }
    }

    func check(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        if let deadline, deadline.isExpired(at: now) {
            throw ResourceRecoveryStoreFailure.make(.deadlineExceeded, scope: scope)
        }
    }
}

/// Descriptor-relative implementation of CON-M17 protected-file operations.
/// Production storage is fixed inside this installation's private Application Support folder.
public actor ProtectedFileStore {
    public static let maximumFileBytes: UInt64 = 1_073_741_824
    public static let maximumReadLeases = 512
    public static let maximumRootContexts = 64
    public static let maximumTombstones = 4_096
    public static let maximumLeaseDurationNanoseconds: UInt64 = 120_000_000_000
    static let maximumRetainedRecoveryInventorySessions = 16
    static let maximumRecoveryInventoryRoots = 64
    static let maximumRecoveryInventoryEntries = 8_192

    private let installationID: InstallationID
    private let baseURL: URL
    private let fileManager: FileManager
    private let clock: any MonotonicClock
    private let sourceAccess: (any ProtectedFileSourceAccess)?
    private let identityRecipient: (any ProtectedIdentityRecipient)?
    private let exportLeases: ProtectedFileExportLeaseRegistry
    private let maximumBytes: UInt64
    private let recoveryInventorySessionLimit: Int
    private let recoveryInventoryEntryLimit: Int
    private let fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)?
    private let requiresReservationFence: Bool
    private let sessionID = UUID()

    private var roots: [String: ProtectedFileRootContext] = [:]
    private var rootOrder: [String] = []
    private var stageSessionByID: [UUID: UUID] = [:]
    private var readLeases: [UUID: ProtectedFileReadLease] = [:]
    private var spentReadLeaseOrder: [UUID] = []
    private var spentReadLeases: Set<UUID> = []
    private var storageEpoch: UInt64 = 0
    private var readLeaseEpoch: UInt64 = 0
    private var protectionEpoch: UInt64 = 0
    private var recoveryInventory = ProtectedFileInventoryRegistry()

    /// Production initializer. The caller cannot select an absolute path or shared container.
    public init(
        installationID: InstallationID,
        sourceAccess: (any ProtectedFileSourceAccess)? = nil,
        identityRecipient: (any ProtectedIdentityRecipient)? = nil,
        exportLeases: ProtectedFileExportLeaseRegistry = ProtectedFileExportLeaseRegistry(),
        clock: any MonotonicClock = ProtectedFileSystemClock()
    ) {
        self.installationID = installationID
        self.fileManager = .default
        self.clock = clock
        self.sourceAccess = sourceAccess
        self.identityRecipient = identityRecipient
        self.exportLeases = exportLeases
        self.maximumBytes = Self.maximumFileBytes
        self.recoveryInventorySessionLimit = Self.maximumRetainedRecoveryInventorySessions
        self.recoveryInventoryEntryLimit = Self.maximumRecoveryInventoryEntries
        self.fault = nil
        self.requiresReservationFence = true
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        // Foundation may report the existing macOS /var alias when standardizing a URL.
        // Canonicalize only this OS-provided private container root before descriptor-relative
        // no-follow traversal; caller-supplied test roots remain lexical and are never resolved.
        self.baseURL = support.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("ByStore", isDirectory: true)
            .appendingPathComponent("ProtectedFiles", isDirectory: true)

    }

    /// Isolated filesystem fixture initializer; unavailable to production clients.
    init(
        rootURL: URL,
        installationID: InstallationID,
        sourceAccess: (any ProtectedFileSourceAccess)? = nil,
        identityRecipient: (any ProtectedIdentityRecipient)? = nil,
        exportLeases: ProtectedFileExportLeaseRegistry? = nil,
        clock: any MonotonicClock = ProtectedFileSystemClock(),
        fileManager: FileManager = .default,
        maximumBytes: UInt64 = ProtectedFileStore.maximumFileBytes,
        inventorySessionLimit: Int = ProtectedFileStore.maximumRetainedRecoveryInventorySessions,
        inventoryEntryLimit: Int = ProtectedFileStore.maximumRecoveryInventoryEntries,
        fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil
    ) {
        self.installationID = installationID
        // Keep the injected path lexical so secureCreateDirectoryTree can reject any symlink
        // supplied by the fixture instead of silently canonicalizing it.
        self.baseURL = rootURL
        self.fileManager = fileManager
        self.clock = clock
        self.sourceAccess = sourceAccess
        self.identityRecipient = identityRecipient
        self.exportLeases = exportLeases ?? ProtectedFileExportLeaseRegistry(clock: clock)
        self.maximumBytes = max(1, min(maximumBytes, Self.maximumFileBytes))
        self.recoveryInventorySessionLimit = max(
            1, min(inventorySessionLimit, Self.maximumRetainedRecoveryInventorySessions)
        )
        self.recoveryInventoryEntryLimit = max(
            1, min(inventoryEntryLimit, Self.maximumRecoveryInventoryEntries)
        )
        self.fault = fault
        self.requiresReservationFence = false
    }

    /// Executes one typed file command. Authorization and cancellation are checked before and
    /// after source borrowing and immediately before effectful filesystem operations.
    public func files(_ command: ProtectedFileCommand, authorization: FileScope) async throws -> FileReceipt {
        if case .stage(let stage) = command, stage.source.directStageOwner != nil {
            throw ProtectedFileFailure.make(.userRejected, operation: command.operation, scope: command.scope)
        }
        // Even an unknown effect can have changed the physical namespace. Invalidate snapshots
        // before dispatch so a lost result can never preserve a stale recovery observation.
        storageEpoch &+= 1
        do {
            return try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                try validateAgain(command, authorization: authorization)
                for identity in reservationIdentities(for: command, authorization: authorization) {
                    try admission.validate(identity, scope: authorization.scope, storage: .files)
                }
                if case .stage(let staged) = command, case .transfer = staged.source {
                    try admission.validate(nil, scope: authorization.scope)
                }
                switch command {
                case .remove(let file, _), .cleanupStage(let file, _), .cleanup(let file, _, _):
                    try admission.validateBackupFileRemoval(file)
                default: break
                }
                let root = try rootContext(for: authorization, admission: admission)
                switch command {
                case .stage(let stage):
                    return try stageFile(stage, command: command, authorization: authorization, root: root)
                case .promote(let file, let expectedRevision):
                    return try promote(file, expectedRevision: expectedRevision, command: command, authorization: authorization, root: root)
                case .read(let file, let requestedDeadline):
                    return try issueReadLease(file, requestedDeadline: requestedDeadline, command: command, authorization: authorization, root: root)
                case .remove(let file, let expectedRevision):
                    return try remove(file, expectedRevision: expectedRevision, command: command, authorization: authorization, root: root, cleanup: false)
                case .cleanupStage(let file, let expectedRevision):
                    return try remove(file, expectedRevision: expectedRevision, command: command, authorization: authorization, root: root, cleanup: true)
                case .cleanup:
                    // Cleanup attempts require the PrivateStore-issued reservation exception.
                    // The public command entry point never grants that exception.
                    throw ProtectedFileFailure.make(.userRejected, operation: command.operation, scope: command.scope)
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch let error as ProtectedFilePOSIXError {
            throw normalize(error, operation: command.operation, scope: command.scope)
        } catch {
            throw ProtectedFileFailure.make(.unavailable, operation: command.operation, scope: command.scope)
        }
    }

    /// Performs an exact P18 cleanup only while the matching durable executing receipt has
    /// been admitted by PrivateStore. Ordinary callers cannot obtain this admission token.
    func dispatchReservedCleanup(
        _ identity: ResourceCleanupIdentity,
        expectedRevision: UInt64,
        deadline: MonotonicDeadline,
        expectedEpochs: ProtectedFileCleanupEpochs,
        admission: PrivateStoreResourceAdmission
    ) throws -> ResourceCleanupBackendObservation {
        guard case .file(let file) = identity.resource.reference else {
            throw ProtectedFileFailure.make(.invalidInput, operation: identity.operation,
                                            scope: identity.resource.key.partition.scope)
        }
        let attempt = identity.operation
        let command = ProtectedFileCommand.cleanup(file, attempt: attempt, expectedRevision: expectedRevision)
        let authorization = try FileScope(
            rootID: file.rootID,
            owner: file.owner,
            operation: attempt,
            scope: file.scope,
            generations: file.generations,
            allowedActions: [.delete],
            deadline: deadline
        )
        guard cleanupEpochs() == expectedEpochs else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: attempt, scope: file.scope)
        }
        storageEpoch &+= 1
        try command.validate(authorization: authorization, at: clock.now())
        guard !Task.isCancelled else {
            throw ProtectedFileFailure.make(.cancelled, operation: attempt, scope: file.scope,
                                            domain: .cancellation, certainty: .cancelled)
        }
        try admission.validate(
            RecoveryPhysicalResourceIdentity.from(file), scope: file.scope, storage: .files
        )
        let root = try rootContext(for: authorization, admission: admission)
        let backendReceiptID = UUID()
        var terminalReceiptObserved = false
        do {
            let receipt = try remove(
                file, expectedRevision: expectedRevision, command: command,
                authorization: authorization, root: root, cleanup: true
            )
            if case .cleaned(let cleaned) = receipt.outcome, cleaned == file {
                terminalReceiptObserved = true
            }
        } catch {
            // Readback below, not the thrown error, determines whether the target is intact.
        }
        return try cleanupReadback(
            file, identity: identity, attempt: attempt, receiptID: backendReceiptID,
            terminalReceiptObserved: terminalReceiptObserved,
            allowPersistedTerminalMarker: false,
            authorization: authorization, root: root
        )
    }

    /// Performs read-only reconciliation of one unresolved cleanup attempt. A durable
    /// attempt-specific terminal tombstone is the only file evidence accepted for absence.
    func observeReservedCleanup(
        _ identity: ResourceCleanupIdentity,
        deadline: MonotonicDeadline,
        admission: PrivateStoreResourceAdmission
    ) throws -> ResourceCleanupBackendObservation {
        guard case .file(let file) = identity.resource.reference else {
            throw ProtectedFileFailure.make(.invalidInput, operation: identity.operation,
                                            scope: identity.resource.key.partition.scope)
        }
        let attempt = identity.operation
        let command = ProtectedFileCommand.cleanup(file, attempt: attempt, expectedRevision: file.revision)
        let authorization = try FileScope(
            rootID: file.rootID,
            owner: file.owner,
            operation: attempt,
            scope: file.scope,
            generations: file.generations,
            allowedActions: [.delete],
            deadline: deadline
        )
        try command.validate(authorization: authorization, at: clock.now())
        try admission.validate(
            RecoveryPhysicalResourceIdentity.from(file), scope: file.scope, storage: .files
        )
        let root = try observationalRootContext(for: authorization, requiringStaging: file.revision == 1)
        defer { root.releaseObservationLock() }
        return try cleanupReadback(
            file, identity: identity, attempt: attempt, receiptID: UUID(),
            terminalReceiptObserved: false, allowPersistedTerminalMarker: true,
            authorization: authorization, root: root
        )
    }

    private func cleanupReadback(
        _ file: ProtectedFileReference,
        identity: ResourceCleanupIdentity,
        attempt: OperationIdentity,
        receiptID: UUID,
        terminalReceiptObserved: Bool,
        allowPersistedTerminalMarker: Bool,
        authorization: FileScope,
        root: ProtectedFileRootContext
    ) throws -> ResourceCleanupBackendObservation {
        // Keep the existing readback fault boundary usable for the P18 terminal-marker
        // interruption case. This runs before any marker or resource observation.
        if let code = fault?(.readback) { throw ProtectedFilePOSIXError(code) }
        let markerName = try tombstoneName(file, action: "cleaned", attempt: attempt, terminal: false)
        let marker = try readFileIfPresent(root.tombstonesFD, name: markerName, maximumBytes: 4_096)
        let expectedMarker = try tombstoneData(file, action: "cleaned", attempt: attempt)
        let terminalName = try tombstoneName(file, action: "cleaned", attempt: attempt, terminal: true)
        let terminalMarker = try readFileIfPresent(root.tombstonesFD, name: terminalName, maximumBytes: 4_096)
        let trashName = markerName + ".trash"
        let trash = try openDirectoryIfPresent(root.tombstonesFD, name: trashName)
        if let trash { Darwin.close(trash) }
        let target = try locateIfPresent(file, root: root)
        var state: ResourceCleanupBackendObservation.TargetState = .indeterminate
        var noPartialRetirement = false
        let intentIsConsistent = marker == nil || marker == expectedMarker
        let terminalIsConsistent = terminalMarker == nil || terminalMarker == expectedMarker
        if let target {
            defer { target.close() }
            try withVerifiedMapping(file, location: target, until: authorization.deadline) { _ in }
            if trash == nil, intentIsConsistent, terminalMarker == nil, terminalIsConsistent {
                state = .present
                noPartialRetirement = true
            }
        } else if trash == nil,
                  (terminalReceiptObserved || (allowPersistedTerminalMarker && terminalMarker == expectedMarker)),
                  marker == expectedMarker, terminalMarker == expectedMarker {
            state = .absent
            noPartialRetirement = true
        }
        let material = ProtectedFileCleanupReadbackMaterial(
            version: 1,
            file: file,
            attempt: attempt,
            receiptID: receiptID,
            markerDigest: marker.map { Self.digest($0) } ?? "",
            state: state.rawValue
        )
        let digest = Self.digest(try RecoveryRecordCodec.canonicalEncode(material))
        return ResourceCleanupBackendObservation(
            identity: identity,
            backendOperation: attempt,
            generation: file.generations,
            receiptID: receiptID,
            backend: .protectedFileDescriptor,
            readbackDigest: digest,
            targetState: state,
            noPartialRetirement: noPartialRetirement
        )
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Read-only storage discovery for M17. This deliberately does not use `rootContext`,
    /// because opening a normal file context may reclaim abandoned staged data.
    func recoveryStorageInventoryPage(
        _ request: RecoveryInventoryRequest,
        registeredBindings: [RecoveryPhysicalResourceIdentity]
    ) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        guard case .storage(let partition) = request.query.target,
              case .files = partition.storage,
              partition.scope.installationID == installationID,
              request.query.view.revision.scope.installationID == installationID else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        try request.query.view.validate(at: clock.now())
        return try await PrivateStoreProcessGate.shared.withResourceAdmission(
            scope: partition.scope, requireLoaded: requiresReservationFence
        ) { admission in
            try self.buildRecoveryStoragePage(request, partition: partition,
                                              registeredBindings: registeredBindings,
                                              admission: admission)
        }
    }

    /// Checks exact promoted objects without opening an ordinary file context, which may
    /// reclaim staging. M17 holds its admission barrier across this read and the metadata CAS.
    func verifyProviderCommitments(
        _ files: [ProtectedFileReference], deadline: MonotonicDeadline,
        operation: OperationIdentity, admission: PrivateStoreResourceAdmission
    ) throws {
        try verifyFileCommitments(files, owner: .anisette, deadline: deadline, operation: operation, admission: admission)
    }

    func verifyFileCommitments(
        _ files: [ProtectedFileReference], owner: ProtectedValueOwner, deadline: MonotonicDeadline,
        operation: OperationIdentity, admission: PrivateStoreResourceAdmission, requireUnleased: Bool = false
    ) throws {
        if requireUnleased {
            let now = clock.now()
            pruneReadLeases(at: now)
            let active = Set(readLeases.values.map { $0.file.id }).union(exportLeases.recoverySnapshot(at: now).activeOutputIDs)
            guard files.allSatisfy({ !active.contains($0.id) }) else {
                throw ProtectedFileFailure.make(.userRejected, operation: operation, scope: files.first?.scope)
            }
        }
        for file in files {
            let authorization = try FileScope(rootID: file.rootID, owner: owner, operation: file.operation,
                scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: deadline)
            try validateAgain(.read(file, leaseDeadline: deadline), authorization: authorization)
            try admission.validate(RecoveryPhysicalResourceIdentity.from(file), scope: file.scope, storage: .files)
            do {
                let root = try observationalRootContext(for: authorization, requiringStaging: file.revision == 1)
                let location = try locate(file, root: root)
                defer { location.close() }
                try withVerifiedMapping(file, location: location, until: deadline) { _ in }
            } catch let failure as Failure {
                throw failure
            } catch let error as ProtectedFilePOSIXError {
                throw normalize(error, operation: operation, scope: file.scope)
            } catch {
                throw ProtectedFileFailure.make(.unavailable, operation: operation, scope: file.scope)
            }
        }
    }

    func cleanupEpochs() -> ProtectedFileCleanupEpochs {
        ProtectedFileCleanupEpochs(
            storage: storageEpoch,
            readLease: readLeaseEpoch,
            exportLease: exportLeases.recoverySnapshot(at: clock.now()).epoch,
            protection: protectionEpoch
        )
    }

    func endRecoveryInventory(_ view: ResourceRecoveryView) {
        let remainingScans = recoveryInventory.scans.filter { $0.value.query.view != view }
        let remainingIDs = Set(remainingScans.keys)
        recoveryInventory.scans = remainingScans
        recoveryInventory.scanOrder.removeAll { !remainingIDs.contains($0) }
        recoveryInventory.cursorToScan = recoveryInventory.cursorToScan.filter { remainingIDs.contains($0.value) }
        recoveryInventory.initialQueryToScan = recoveryInventory.initialQueryToScan.filter {
            remainingIDs.contains($0.value)
        }
    }

    var recoveryInventoryRetentionForTesting: (
        sessionCount: Int,
        snapshotEntryCount: Int,
        cachedPageEntryCount: Int,
        cursorMappingCount: Int
    ) {
        let scans = Array(recoveryInventory.scans.values)
        return (
            sessionCount: scans.count,
            snapshotEntryCount: scans.reduce(0) { $0 + $1.entries.count },
            cachedPageEntryCount: scans.reduce(0) {
                $0 + ($1.initialPage?.entries.count ?? 0) + ($1.cachedPage?.entries.count ?? 0)
            },
            cursorMappingCount: recoveryInventory.cursorToScan.count
        )
    }

    private func buildRecoveryStoragePage(
        _ request: RecoveryInventoryRequest,
        partition: RecoveryPartition,
        registeredBindings: [RecoveryPhysicalResourceIdentity],
        admission: PrivateStoreResourceAdmission
    ) throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        try request.query.view.validate(at: clock.now())
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
        }
        let snapshot = try recoveryStorageSnapshot(
            query: request.query, partition: partition,
            registeredBindings: registeredBindings, admission: admission
        )
        var updated = recoveryInventory

        if let cursor = request.after {
            guard let scanID = updated.cursorToScan[cursor.id],
                  var scan = updated.scans[scanID], scan.query == request.query,
                  scan.inventoryRevision > 0, cursor.inventoryRevision == scan.inventoryRevision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            if scan.cachedInputCursorID == cursor.id,
               scan.cachedInputScannedCount == cursor.scannedCount,
               let cached = scan.cachedPage {
                guard matches(snapshot, scan: scan) else {
                    let stale = try incompleteRecoveryPage(request, issue: .stale)
                    updated.invalidate(&scan, id: scanID, preservingRetryCursor: cursor, with: stale)
                    recoveryInventory = updated
                    return stale
                }
                return cached
            }
            guard !scan.invalidated, !scan.exhausted,
                  scan.currentCursorID == cursor.id,
                  cursor.scannedCount == scan.emittedCount else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            guard snapshot.issue == nil, matches(snapshot, scan: scan) else {
                let stale = try incompleteRecoveryPage(request, issue: snapshot.issue == nil ? .stale : snapshot.issue!)
                updated.invalidate(&scan, id: scanID, preservingRetryCursor: cursor, with: stale)
                recoveryInventory = updated
                return stale
            }
            let page = try advanceRecoveryStorageScan(&scan, request: request, scanID: scanID,
                                                      registry: &updated)
            updated.scans[scanID] = scan
            recoveryInventory = updated
            return page
        }

        if let scanID = updated.initialQueryToScan[request.query],
           var scan = updated.scans[scanID], let cached = scan.initialPage {
            guard matches(snapshot, scan: scan) else {
                let stale = try incompleteRecoveryPage(request, issue: .stale)
                updated.invalidate(&scan, id: scanID, preservingRetryCursor: nil, with: stale)
                recoveryInventory = updated
                return stale
            }
            return cached
        }

        if let issue = snapshot.issue {
            let entries = Array(snapshot.entries.prefix(RecoveryInventoryPage<RecoveryStorageEntry>.capacity))
            return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(issue))
        }
        guard updated.scans.count < recoveryInventorySessionLimit
                || updated.evictOldestTerminal() else {
            return try incompleteRecoveryPage(request, issue: .unavailable)
        }
        let scanID = UUID()
        var scan = ProtectedFileInventoryScan(
            query: request.query, entries: snapshot.entries, fingerprint: snapshot.fingerprint,
            inventoryRevision: snapshot.inventoryRevision, storageEpoch: snapshot.storageEpoch,
            readLeaseEpoch: snapshot.readLeaseEpoch, exportLeaseEpoch: snapshot.exportLeaseEpoch,
            protectionEpoch: snapshot.protectionEpoch
        )
        let page = try advanceRecoveryStorageScan(&scan, request: request, scanID: scanID,
                                                  registry: &updated)
        scan.initialPage = page
        updated.retain(scan, for: scanID)
        updated.initialQueryToScan[request.query] = scanID
        recoveryInventory = updated
        return page
    }

    private func advanceRecoveryStorageScan(
        _ scan: inout ProtectedFileInventoryScan,
        request: RecoveryInventoryRequest,
        scanID: UUID,
        registry: inout ProtectedFileInventoryRegistry
    ) throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        let start = Int(scan.emittedCount)
        let endIndex = min(start + RecoveryInventoryPage<RecoveryStorageEntry>.capacity, scan.entries.count)
        let entries = Array(scan.entries[start..<endIndex])
        let (nextCount, overflow) = scan.emittedCount.addingReportingOverflow(UInt64(entries.count))
        guard !overflow else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scan.query.view.revision.scope)
        }
        let pageEnd: RecoveryInventoryPageEnd
        if endIndex == scan.entries.count {
            scan.exhausted = true
            scan.currentCursorID = nil
            pageEnd = .complete(RecoveryInventoryAttestation(
                id: UUID(), query: scan.query, inventoryRevision: scan.inventoryRevision,
                scannedCount: nextCount
            ))
        } else {
            let cursor = try RecoveryInventoryCursor(
                id: UUID(), query: scan.query, scannedCount: nextCount,
                inventoryRevision: scan.inventoryRevision
            )
            scan.currentCursorID = cursor.id
            registry.cursorToScan[cursor.id] = scanID
            pageEnd = .next(cursor)
        }
        let page = try RecoveryInventoryPage(request: request, entries: entries, end: pageEnd)
        scan.emittedCount = nextCount
        scan.cachedInputCursorID = request.after?.id
        scan.cachedInputScannedCount = request.after?.scannedCount
        scan.cachedPage = request.after == nil ? nil : page
        if scan.exhausted {
            // Retry pages contain the contractually replayable results. The full sorted
            // snapshot is no longer needed once no continuation cursor remains.
            scan.entries.removeAll(keepingCapacity: false)
        }
        return page
    }

    private func matches(_ snapshot: ProtectedFileInventorySnapshot,
                         scan: ProtectedFileInventoryScan) -> Bool {
        !scan.invalidated
            && snapshot.issue == nil
            && snapshot.fingerprint == scan.fingerprint
            && snapshot.storageEpoch == scan.storageEpoch
            && snapshot.readLeaseEpoch == scan.readLeaseEpoch
            && snapshot.exportLeaseEpoch == scan.exportLeaseEpoch
            && snapshot.protectionEpoch == scan.protectionEpoch
    }

    private func incompleteRecoveryPage(
        _ request: RecoveryInventoryRequest,
        issue: RecoveryInventoryIssue
    ) throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(issue))
    }

    private func recoveryStorageSnapshot(
        query: RecoveryInventoryQuery,
        partition: RecoveryPartition,
        registeredBindings: [RecoveryPhysicalResourceIdentity],
        admission: PrivateStoreResourceAdmission
    ) throws -> ProtectedFileInventorySnapshot {
        let now = clock.now()
        pruneReadLeases(at: now)
        let readLeaseIDs = Set(readLeases.values.map { $0.file.id })
        let exportSnapshot = exportLeases.recoverySnapshot(at: now)
        let activeLeaseIDs = readLeaseIDs.union(exportSnapshot.activeOutputIDs)
        let rootID: UUID
        if case .files(let value) = partition.storage { rootID = value } else {
            return incompleteProtectedFileSnapshot(.unsupportedFamily)
        }
        let matchingBindings = registeredBindings.filter {
            $0.installationID == installationID
                && $0.storage == .files
                && $0.rootID == rootID
                && $0.family == partition.family
                && $0.owner == partition.owner
                && $0.scope == partition.scope
        }.sorted { $0.stableIdentity < $1.stableIdentity }
        let unrelatedSameRoot = registeredBindings.contains {
            $0.installationID == installationID && $0.storage == .files && $0.rootID == rootID
                && ($0.family != partition.family || $0.owner != partition.owner || $0.scope != partition.scope)
        }

        var accumulator = ProtectedFileInventoryAccumulator()
        accumulator.deadline = query.view.deadline
        accumulator.scope = partition.scope
        if unrelatedSameRoot { accumulator.record(.conflicting) }
        if Set(matchingBindings.map(\.stableIdentity)).count != matchingBindings.count {
            accumulator.record(.conflicting)
        }
        accumulator.transcript.append("view:\(query.view.revision.value)")
        accumulator.transcript.append("root:\(rootID.uuidString.lowercased())")
        accumulator.transcript.append("partition:\(partition.family.rawValue):\(partition.owner.rawValue)")
        accumulator.transcript.append("scope:\(String(reflecting: partition.scope))")
        accumulator.transcript.append("storageEpoch:\(storageEpoch)")
        accumulator.transcript.append("readLeaseEpoch:\(readLeaseEpoch)")
        accumulator.transcript.append("exportLeaseEpoch:\(exportSnapshot.epoch)")
        accumulator.transcript.append("protectionEpoch:\(protectionEpoch)")
        accumulator.transcript.append(contentsOf: matchingBindings.map { "binding:\($0.stableIdentity)" })
        accumulator.transcript.append(contentsOf: activeLeaseIDs.sorted(by: { $0.uuidString < $1.uuidString }).map {
            "activeLease:\($0.uuidString.lowercased())"
        })

        var generations = Set(matchingBindings.map(\.generations))
        generations.insert(ContextGenerations())
        let orderedGenerations = generations.sorted { generationSortKey($0) < generationSortKey($1) }
        guard orderedGenerations.count <= Self.maximumRecoveryInventoryRoots else {
            accumulator.record(.partial)
            return finishProtectedFileSnapshot(accumulator, readLeaseEpoch: readLeaseEpoch,
                                               exportLeaseEpoch: exportSnapshot.epoch)
        }

        var presentRootCount = 0
        for generations in orderedGenerations {
            try accumulator.check(at: clock.now())
            let bindings = matchingBindings.filter { $0.generations == generations }
            do {
                guard let result = try inventoryRecoveryRoot(
                    partition: partition, rootID: rootID, generations: generations,
                    expectedBindings: matchingBindings, activeLeaseIDs: activeLeaseIDs,
                    admission: admission, accumulator: &accumulator
                ) else {
                    if !bindings.isEmpty { accumulator.record(.partial) }
                    accumulator.transcript.append("missingRoot:\(generationSortKey(generations))")
                    continue
                }
                presentRootCount += 1
                accumulator.transcript.append("rootIdentity:\(result.identity.device):\(result.identity.inode)")
            } catch let error as ProtectedFilePOSIXError {
                accumulator.record(inventoryIssue(for: error))
                accumulator.transcript.append("rootFailure:\(generationSortKey(generations)):\(error.code)")
            } catch let failure as Failure where failure.code == .cancelled || failure.code == .deadlineExceeded {
                throw failure
            } catch {
                accumulator.record(.unavailable)
                accumulator.transcript.append("rootFailure:\(generationSortKey(generations)):unknown")
            }
            let expected = matchingBindings.filter { $0.generations == generations }
            if !expected.allSatisfy({ accumulator.observedBindingIdentities.contains($0.stableIdentity) }) {
                accumulator.record(.partial)
            }
        }

        if presentRootCount == 0 { accumulator.record(.unavailable) }
        return finishProtectedFileSnapshot(accumulator, readLeaseEpoch: readLeaseEpoch,
                                           exportLeaseEpoch: exportSnapshot.epoch)
    }

    private func incompleteProtectedFileSnapshot(_ issue: RecoveryInventoryIssue) -> ProtectedFileInventorySnapshot {
        let digest = Data(SHA256.hash(data: Data("incomplete".utf8)))
        return ProtectedFileInventorySnapshot(
            entries: [], issue: issue, fingerprint: hex(digest), inventoryRevision: 1,
            storageEpoch: storageEpoch, readLeaseEpoch: readLeaseEpoch,
            exportLeaseEpoch: 0, protectionEpoch: protectionEpoch
        )
    }

    private func finishProtectedFileSnapshot(
        _ accumulator: ProtectedFileInventoryAccumulator,
        readLeaseEpoch: UInt64,
        exportLeaseEpoch: UInt64
    ) -> ProtectedFileInventorySnapshot {
        let entries = accumulator.entries.sorted { storageEntryKey($0) < storageEntryKey($1) }
        var transcript = accumulator.transcript
        transcript.append(contentsOf: entries.map { "entry:\(storageEntryKey($0))" })
        transcript.sort()
        let digest = Data(SHA256.hash(data: Data(transcript.joined(separator: "\n").utf8)))
        var revision: UInt64 = 0
        for byte in digest.prefix(MemoryLayout<UInt64>.size) { revision = (revision << 8) | UInt64(byte) }
        if revision == 0 { revision = 1 }
        return ProtectedFileInventorySnapshot(
            entries: entries, issue: accumulator.issue, fingerprint: hex(digest),
            inventoryRevision: revision, storageEpoch: storageEpoch,
            readLeaseEpoch: readLeaseEpoch, exportLeaseEpoch: exportLeaseEpoch,
            protectionEpoch: protectionEpoch
        )
    }

    private func inventoryRecoveryRoot(
        partition: RecoveryPartition,
        rootID: UUID,
        generations: ContextGenerations,
        expectedBindings: [RecoveryPhysicalResourceIdentity],
        activeLeaseIDs: Set<UUID>,
        admission: PrivateStoreResourceAdmission,
        accumulator: inout ProtectedFileInventoryAccumulator
    ) throws -> (identity: ProtectedFileInventoryPhysicalIdentity, present: Bool)? {
        let bindingData = try rootBinding(
            rootID: rootID, owner: partition.owner, scope: partition.scope, generations: generations
        )
        let rootDigest = Data(SHA256.hash(data: bindingData))
        let rootName = hex(rootDigest)
        let path = baseURL
            .appendingPathComponent("i-" + installationID.rawValue.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(partition.owner.rawValue, isDirectory: true)
            .appendingPathComponent(rootName, isDirectory: true).path
        guard let rootFD = try openDirectoryTreeIfPresent(path) else { return nil }
        var descriptors = [rootFD]
        defer { descriptors.reversed().forEach { _ = Darwin.close($0) } }
        try validatePrivateDirectory(rootFD)
        guard try readPrivateMetadataFile(rootFD, name: "root.binding", maximumBytes: 64) == rootDigest else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        if let code = fault?(.inventoryRootOpened) { throw ProtectedFilePOSIXError(code) }
        try accumulator.check(at: clock.now())
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else { throw ProtectedFilePOSIXError(errno) }
        let rootIdentity = ProtectedFileInventoryPhysicalIdentity(
            device: UInt64(rootInfo.st_dev), inode: UInt64(rootInfo.st_ino)
        )
        if let prior = accumulator.rootIdentities[rootIdentity], prior != rootName {
            accumulator.record(.conflicting)
        } else {
            accumulator.rootIdentities[rootIdentity] = rootName
        }
        appendStat("root", rootInfo, to: &accumulator)

        let operationLockFD = openat(rootFD, "operation.lock", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard operationLockFD >= 0 else { throw ProtectedFilePOSIXError(errno) }
        descriptors.append(operationLockFD)
        try validatePrivateFileDescriptor(operationLockFD)
        var lockInfo = stat()
        guard fstat(operationLockFD, &lockInfo) == 0 else { throw ProtectedFilePOSIXError(errno) }
        guard flock(operationLockFD, LOCK_SH | LOCK_NB) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        defer { _ = flock(operationLockFD, LOCK_UN) }
        appendStat("operationLock", lockInfo, to: &accumulator)

        let stagingFD = try openInventoryDirectory(rootFD, name: "staging", descriptors: &descriptors)
        let objectsFD = try openInventoryDirectory(rootFD, name: "objects", descriptors: &descriptors)
        let sessionsFD = try openInventoryDirectory(rootFD, name: "sessions", descriptors: &descriptors)
        let tombstonesFD = try openInventoryDirectory(rootFD, name: "tombstones", descriptors: &descriptors)
        let rootNames = try boundedDirectoryNames(
            rootFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        let expectedRootNames: Set<String> = [".", "..", "root.binding", "operation.lock", "staging", "objects", "sessions", "tombstones"]
        for name in rootNames.sorted() {
            accumulator.transcript.append("rootName:\(name)")
            if !expectedRootNames.contains(name) { accumulator.record(.corrupt) }
        }

        let objectNames = try boundedDirectoryNames(
            objectsFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        for name in objectNames.sorted() where name != "." && name != ".." {
            if Task.isCancelled { throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope) }
            accumulator.transcript.append("objectName:\(name)")
            guard let id = fileID(from: name, suffix: ".r2") else {
                accumulator.record(.corrupt)
                continue
            }
            do {
                try inventoryRecoveryFile(
                    name: name, expectedID: id, parentFD: objectsFD, partition: partition,
                    generations: generations, expectedBindings: expectedBindings,
                    expectedRevision: 2, staged: false, sessionActive: false,
                    activeLeaseIDs: activeLeaseIDs, admission: admission,
                    accumulator: &accumulator
                )
            } catch let error as ProtectedFilePOSIXError {
                accumulator.record(inventoryIssue(for: error))
                accumulator.transcript.append("objectFailure:\(name):\(error.code)")
            }
        }

        let stageNames = try boundedDirectoryNames(
            stagingFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        var observedSessions = Set<String>()
        for session in stageNames.sorted() where session != "." && session != ".." {
            accumulator.transcript.append("stageSession:\(session)")
            guard UUID(uuidString: session)?.uuidString.lowercased() == session else {
                accumulator.record(.corrupt)
                continue
            }
            observedSessions.insert(session)
            do {
                let sessionFD = try openDirectory(stagingFD, name: session)
                descriptors.append(sessionFD)
                try validateDirectoryEntry(sessionFD, parentFD: stagingFD, name: session)
                try validatePrivateDirectory(sessionFD)
                var sessionInfo = stat()
                guard fstat(sessionFD, &sessionInfo) == 0 else { throw ProtectedFilePOSIXError(errno) }
                appendStat("session:\(session)", sessionInfo, to: &accumulator)
                let sessionActive = try isSessionActive(session, sessionsFD: sessionsFD)
                let candidates = try boundedDirectoryNames(
                    sessionFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
                )
                for name in candidates.sorted() where name != "." && name != ".." {
                    accumulator.transcript.append("stagedName:\(session):\(name)")
                    guard let id = fileID(from: name, suffix: ".candidate") else {
                        accumulator.record(.partial)
                        continue
                    }
                    do {
                        try inventoryRecoveryFile(
                            name: name, expectedID: id, parentFD: sessionFD, partition: partition,
                            generations: generations, expectedBindings: expectedBindings,
                            expectedRevision: 1, staged: true, sessionActive: sessionActive,
                            activeLeaseIDs: activeLeaseIDs, admission: admission,
                            accumulator: &accumulator
                        )
                    } catch let error as ProtectedFilePOSIXError {
                        accumulator.record(inventoryIssue(for: error))
                        accumulator.transcript.append("stagedFailure:\(session):\(name):\(error.code)")
                    }
                }
            } catch let error as ProtectedFilePOSIXError {
                accumulator.record(inventoryIssue(for: error))
            }
        }

        let lockNames = try boundedDirectoryNames(
            sessionsFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        var observedLockSessions = Set<String>()
        for name in lockNames.sorted() where name != "." && name != ".." {
            accumulator.transcript.append("sessionLockName:\(name)")
            guard name.hasSuffix(".lock") else { accumulator.record(.corrupt); continue }
            let session = String(name.dropLast(".lock".count))
            guard UUID(uuidString: session)?.uuidString.lowercased() == session else {
                accumulator.record(.corrupt)
                continue
            }
            observedLockSessions.insert(session)
            if !observedSessions.contains(session) { accumulator.record(.partial) }
        }
        if observedSessions != observedLockSessions { accumulator.record(.partial) }

        let tombstoneNames = try boundedDirectoryNames(
            tombstonesFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        for name in tombstoneNames.sorted() where name != "." && name != ".." {
            accumulator.transcript.append("tombstone:\(name)")
            do {
                if name.hasSuffix(".trash") {
                    accumulator.record(.partial)
                    continue
                }
                guard validTombstoneName(name),
                      let bytes = try readPrivateMetadataFile(tombstonesFD, name: name, maximumBytes: 4_096),
                      validTombstone(bytes, filename: name) else {
                    accumulator.record(.corrupt)
                    continue
                }
                accumulator.transcript.append("tombstoneDigest:\(hex(Data(SHA256.hash(data: bytes))))")
            } catch let error as ProtectedFilePOSIXError {
                accumulator.record(inventoryIssue(for: error))
            }
        }

        try validateInventoryDirectory(objectsFD, parentFD: rootFD, name: "objects")
        try validateInventoryDirectory(stagingFD, parentFD: rootFD, name: "staging")
        try validateInventoryDirectory(sessionsFD, parentFD: rootFD, name: "sessions")
        try validateInventoryDirectory(tombstonesFD, parentFD: rootFD, name: "tombstones")
        guard let reopened = try openDirectoryTreeIfPresent(path) else { throw ProtectedFilePOSIXError(ESTALE) }
        defer { _ = Darwin.close(reopened) }
        var reopenedInfo = stat()
        guard fstat(reopened, &reopenedInfo) == 0,
              reopenedInfo.st_dev == rootInfo.st_dev,
              reopenedInfo.st_ino == rootInfo.st_ino else { throw ProtectedFilePOSIXError(ESTALE) }
        try accumulator.check(at: clock.now())
        return (rootIdentity, true)
    }

    private func inventoryRecoveryFile(
        name: String,
        expectedID: UUID,
        parentFD: Int32,
        partition: RecoveryPartition,
        generations: ContextGenerations,
        expectedBindings: [RecoveryPhysicalResourceIdentity],
        expectedRevision: UInt64,
        staged: Bool,
        sessionActive: Bool,
        activeLeaseIDs: Set<UUID>,
        admission: PrivateStoreResourceAdmission,
        accumulator: inout ProtectedFileInventoryAccumulator
    ) throws {
        try accumulator.check(at: clock.now())
        if let code = fault?(.inventoryStat) { throw ProtectedFilePOSIXError(code) }
        let directoryFD = try openDirectory(parentFD, name: name)
        defer { _ = Darwin.close(directoryFD) }
        if let code = fault?(.inventoryAfterDirectoryOpen) { throw ProtectedFilePOSIXError(code) }
        try validateDirectoryEntry(directoryFD, parentFD: parentFD, name: name)
        try validatePrivateDirectory(directoryFD)
        let recordNames = try boundedDirectoryNames(
            directoryFD, budget: &accumulator.remainingWork, deadline: accumulator.deadline, scope: accumulator.scope
        )
        let expectedRecordNames: Set<String> = [".", "..", "binding", "data"]
        if !expectedRecordNames.isSubset(of: Set(recordNames))
            || recordNames.contains(where: { !expectedRecordNames.contains($0) }) {
            accumulator.record(.corrupt)
        }
        let bindingBytes = try readPrivateMetadataFile(directoryFD, name: "binding", maximumBytes: 16_384)
        guard let bindingBytes else { throw ProtectedFilePOSIXError(EBADMSG) }
        let binding: ProtectedFileBinding
        do {
            let value = try JSONDecoder().decode(ProtectedFileBinding.self, from: bindingBytes)
            guard value.formatVersion == 1, value.reference != nil else { throw ProtectedFilePOSIXError(EBADMSG) }
            binding = value
        } catch let error as ProtectedFilePOSIXError {
            throw error
        } catch {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        guard let file = binding.reference,
              file.id == expectedID,
              file.revision == expectedRevision,
              file.rootID == partitionRootID(partition),
              file.owner == partition.owner,
              file.scope == partition.scope else { throw ProtectedFilePOSIXError(EBADMSG) }
        let dataFD = try openData(directoryFD)
        defer { _ = Darwin.close(dataFD) }
        try validateDataEntry(dataFD, directoryFD: directoryFD)
        var directoryInfo = stat()
        var dataInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0, fstat(dataFD, &dataInfo) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        appendStat("record:\(name)", directoryInfo, to: &accumulator)
        appendStat("data:\(name)", dataInfo, to: &accumulator)
        accumulator.transcript.append("binding:\(hex(Data(SHA256.hash(data: bindingBytes))))")

        let resource = try RecoveryResource(partition: partition, reference: .file(file))
        let actualIdentity = RecoveryPhysicalResourceIdentity.from(file)
        let exactBinding = actualIdentity.map { expectedBindings.contains($0) } ?? false
        let hasSameLogicalIdentity = expectedBindings.contains {
            $0.resourceID == file.id && $0.scope == file.scope && $0.rootID == file.rootID
                && $0.family == partition.family
        }
        let generation: RecoveryStorageEntry.Generation
        if exactBinding && file.generations == generations {
            generation = .current
            if let actualIdentity {
                accumulator.observedBindingIdentities.insert(actualIdentity.stableIdentity)
            }
        } else if hasSameLogicalIdentity {
            generation = .stale
            accumulator.record(.stale)
        } else {
            generation = .unavailable
            accumulator.record(.unknownOwner)
        }
        let physicalKey = actualIdentity?.stableIdentity ?? name
        let inode = ProtectedFileInventoryPhysicalIdentity(
            device: UInt64(dataInfo.st_dev), inode: UInt64(dataInfo.st_ino)
        )
        if let prior = accumulator.dataIdentities[inode], prior != physicalKey {
            accumulator.record(.conflicting)
        } else {
            accumulator.dataIdentities[inode] = physicalKey
        }
        if let actualIdentity, admission.isReserved(actualIdentity) {
            accumulator.record(.conflicting)
            accumulator.transcript.append("reserved:\(actualIdentity.stableIdentity)")
        }
        if let actualIdentity {
            if let prior = accumulator.resourceIdentities[actualIdentity.stableIdentity], prior != actualIdentity {
                accumulator.record(.conflicting)
            }
            accumulator.resourceIdentities[actualIdentity.stableIdentity] = actualIdentity
        }
        let lease: RecoveryStorageEntry.Lease = (sessionActive || activeLeaseIDs.contains(file.id))
            ? .activeOrDraining : .unleased
        if let entry = try? RecoveryStorageEntry(
            resource: resource, state: staged ? .staged : .promoted,
            generation: generation, lease: lease
        ) {
            if accumulator.entries.count < recoveryInventoryEntryLimit {
                accumulator.entries.append(entry)
            } else {
                accumulator.record(.partial)
            }
        } else {
            accumulator.record(.corrupt)
        }
    }

    private func openInventoryDirectory(
        _ parentFD: Int32,
        name: String,
        descriptors: inout [Int32]
    ) throws -> Int32 {
        let fd = try openDirectory(parentFD, name: name)
        descriptors.append(fd)
        try validateDirectoryEntry(fd, parentFD: parentFD, name: name)
        try validatePrivateDirectory(fd)
        return fd
    }

    private func openDirectoryTreeIfPresent(_ path: String) throws -> Int32? {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw ProtectedFilePOSIXError(EINVAL) }
        let components = path.split(separator: "/").map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProtectedFilePOSIXError(EINVAL)
        }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard current >= 0 else { throw ProtectedFilePOSIXError(errno) }
        for component in components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            if next < 0 {
                let code = errno
                Darwin.close(current)
                if code == ENOENT { return nil }
                throw ProtectedFilePOSIXError(code)
            }
            var info = stat()
            guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                let code = errno == 0 ? ENOTDIR : errno
                Darwin.close(next)
                Darwin.close(current)
                throw ProtectedFilePOSIXError(code)
            }
            Darwin.close(current)
            current = next
        }
        return current
    }

    private func validatePrivateDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ProtectedFilePOSIXError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(),
              (info.st_mode & 0o777) == 0o700 else { throw ProtectedFilePOSIXError(EBADMSG) }
    }

    private func validatePrivateFileDescriptor(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ProtectedFilePOSIXError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == geteuid(),
              (info.st_mode & 0o777) == 0o600 else { throw ProtectedFilePOSIXError(EBADMSG) }
    }

    private func readPrivateMetadataFile(_ parentFD: Int32, name: String, maximumBytes: Int) throws -> Data? {
        let fd = openat(parentFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw ProtectedFilePOSIXError(errno)
        }
        defer { _ = Darwin.close(fd) }
        var before = stat()
        var named = stat()
        guard fstat(fd, &before) == 0,
              fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard (before.st_mode & S_IFMT) == S_IFREG,
              before.st_dev == named.st_dev,
              before.st_ino == named.st_ino,
              before.st_nlink == 1,
              before.st_uid == geteuid(),
              (before.st_mode & 0o777) == 0o600,
              before.st_size >= 0,
              before.st_size <= maximumBytes else { throw ProtectedFilePOSIXError(EBADMSG) }
        var bytes = Data(count: Int(before.st_size))
        let count = try bytes.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                if Task.isCancelled { throw ResourceRecoveryStoreFailure.make(.cancelled) }
                let readCount = pread(fd, base.advanced(by: offset), buffer.count - offset, off_t(offset))
                if readCount < 0 { if errno == EINTR { continue }; throw ProtectedFilePOSIXError(errno) }
                if readCount == 0 { break }
                offset += readCount
            }
            return offset
        }
        guard count == bytes.count else { throw ProtectedFilePOSIXError(EBADMSG) }
        var after = stat()
        var namedAfter = stat()
        guard fstat(fd, &after) == 0,
              fstatat(parentFD, name, &namedAfter, AT_SYMLINK_NOFOLLOW) == 0,
              sameFileSnapshot(before, after),
              after.st_dev == namedAfter.st_dev,
              after.st_ino == namedAfter.st_ino else { throw ProtectedFilePOSIXError(ESTALE) }
        return bytes
    }

    private func validateInventoryDirectory(_ fd: Int32, parentFD: Int32, name: String) throws {
        try validateDirectoryEntry(fd, parentFD: parentFD, name: name)
        try validatePrivateDirectory(fd)
    }

    private func boundedDirectoryNames(
        _ fd: Int32,
        budget: inout Int,
        deadline: MonotonicDeadline?,
        scope: Scope?
    ) throws -> [String] {
        if let code = fault?(.inventoryEnumeration) { throw ProtectedFilePOSIXError(code) }
        let independent = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard independent >= 0 else { throw ProtectedFilePOSIXError(errno) }
        guard let directory = fdopendir(independent) else {
            let code = errno
            Darwin.close(independent)
            throw ProtectedFilePOSIXError(code)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            if Task.isCancelled { throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope) }
            if let deadline, deadline.isExpired(at: clock.now()) {
                throw ResourceRecoveryStoreFailure.make(.deadlineExceeded, scope: scope)
            }
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw ProtectedFilePOSIXError(errno) }
                break
            }
            guard budget > 0 else { throw ProtectedFilePOSIXError(EFBIG) }
            budget -= 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            names.append(name)
        }
        return names
    }

    private func isSessionActive(_ session: String, sessionsFD: Int32) throws -> Bool {
        let name = session + ".lock"
        let fd = openat(sessionsFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ProtectedFilePOSIXError(errno) }
        defer { _ = Darwin.close(fd) }
        try validatePrivateFileDescriptor(fd)
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(sessionsFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino else { throw ProtectedFilePOSIXError(ESTALE) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        let code = errno
        if code == EWOULDBLOCK || code == EAGAIN { return true }
        throw ProtectedFilePOSIXError(code)
    }

    private func fileID(from name: String, suffix: String) -> UUID? {
        guard name.hasSuffix(suffix) else { return nil }
        let raw = String(name.dropLast(suffix.count))
        guard let value = UUID(uuidString: raw), value.uuidString.lowercased() == raw else { return nil }
        return value
    }

    private func validTombstoneName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard (parts.count == 3 || parts.count == 5),
              let id = UUID(uuidString: parts[0]), id.uuidString.lowercased() == parts[0],
              parts[1].first == "r", UInt64(parts[1].dropFirst()) != nil,
              parts[2] == "removed" || parts[2] == "cleaned" else { return false }
        if parts.count == 5 {
            guard parts[2] == "cleaned", Self.validDigest(parts[3]),
                  parts[4] == "intent" || parts[4] == "done" else { return false }
        }
        return true
    }

    private func validTombstone(_ data: Data, filename: String) -> Bool {
        guard let value = String(data: data, encoding: .utf8) else { return false }
        let fields = value.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let nameFields = filename.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let expectedFieldCount = nameFields.count == 5 ? 9 : 8
        guard fields.count == expectedFieldCount, fields[0] == "bystore-protected-file-v1",
              validTombstoneName(filename), fields[1] == "removed" || fields[1] == "cleaned",
              let id = UUID(uuidString: fields[2]), id.uuidString.lowercased() == fields[2],
              UInt64(fields[3]) != nil,
              let operation = UUID(uuidString: fields[4]), operation.uuidString.lowercased() == fields[4],
              let attempt = UUID(uuidString: fields[5]), attempt.uuidString.lowercased() == fields[5],
              fields[6].count == 64,
              fields[6].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              UInt64(fields[7]) != nil else { return false }
        if nameFields.count == 5 {
            return nameFields[0] == fields[2] && nameFields[1].dropFirst() == fields[3]
                && nameFields[2] == fields[1] && nameFields[3] == fields[8]
                && Self.validDigest(fields[8])
        }
        return nameFields.count == 3 && nameFields[0] == fields[2]
            && nameFields[1].dropFirst() == fields[3] && nameFields[2] == fields[1]
    }

    private func partitionRootID(_ partition: RecoveryPartition) -> UUID {
        if case .files(let rootID) = partition.storage { return rootID }
        return UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    }

    private func generationSortKey(_ generations: ContextGenerations) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(generations)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    private func storageEntryKey(_ entry: RecoveryStorageEntry) -> String {
        let identity = (try? RecoveryPhysicalResourceIdentity.from(entry.resource))?.stableIdentity ?? "unknown"
        let state: String
        switch entry.state { case .stored: state = "stored"; case .staged: state = "staged"; case .promoted: state = "promoted" }
        return "\(identity):\(state):\(generationSortKey(entry.resource.generations))"
    }

    private func inventoryIssue(for error: ProtectedFilePOSIXError) -> RecoveryInventoryIssue {
        switch error.code {
        case EACCES, EPERM: .accessDenied
        case EWOULDBLOCK, EAGAIN: .locked
        case ESTALE: .stale
        case ELOOP, EBADMSG, ENOTDIR, EISDIR: .corrupt
        case ENOENT, EFBIG: .partial
        default: .unavailable
        }
    }

    private func appendStat(_ label: String, _ info: stat, to accumulator: inout ProtectedFileInventoryAccumulator) {
        accumulator.transcript.append(
            "stat:\(label):\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_uid):\(info.st_nlink):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        )
    }

    private func rootBinding(
        rootID: UUID,
        owner: ProtectedValueOwner,
        scope: Scope,
        generations: ContextGenerations
    ) throws -> Data {
        struct Binding: Encodable {
            let version: UInt32
            let installation: UUID
            let root: UUID
            let owner: ProtectedValueOwner
            let scope: Scope
            let generations: ContextGenerations
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Binding(
            version: 1, installation: installationID.rawValue, root: rootID,
            owner: owner, scope: scope, generations: generations
        ))
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private func reservationIdentities(
        for command: ProtectedFileCommand,
        authorization: FileScope
    ) -> [RecoveryPhysicalResourceIdentity?] {
        switch command {
        case .stage(let stage):
            var identities: [RecoveryPhysicalResourceIdentity?] = [
                RecoveryPhysicalResourceIdentity.fromFileOutput(
                    owner: authorization.owner,
                    rootID: authorization.rootID,
                    scope: stage.scope,
                    resourceID: stage.id,
                    generations: stage.generations
                )
            ]
            switch stage.source {
            case .identityExport, .providerRegistryImport, .providerRegistryExport, .anisetteHeaderExport,
                 .databaseImageExport: break
            case .existing(let file): identities.append(RecoveryPhysicalResourceIdentity.from(file))
            case .artifact, .backup:
                // The source adapter owns resolution of these opaque handles. The output
                // root and the handle UUID cannot identify an independent physical source.
                identities.append(nil)
            case .transfer:
                break // The caller checks both storage families for this opaque input.
            }
            return identities
        case .promote(let file, _), .read(let file, _), .remove(let file, _), .cleanupStage(let file, _),
             .cleanup(let file, _, _):
            return [RecoveryPhysicalResourceIdentity.from(file)]
        }
    }

    /// Borrows bytes through a synchronous, nonescaping callback. The actor does not suspend
    /// while bytes are mapped; mutations queue behind it and a shared flock protects other stores.
    public func withBorrowedFile(
        _ lease: ProtectedFileReadLease,
        authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) async throws {
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                let now = clock.now()
                let command = ProtectedFileCommand.read(lease.file, leaseDeadline: lease.deadline)
                try command.validate(authorization: authorization, at: now)
                guard authorization.scope.installationID == installationID,
                      lease.deadline.instant <= authorization.deadline.instant,
                      readLeases[lease.id] == lease,
                      !lease.deadline.isExpired(at: now) else {
                    throw ProtectedFileFailure.make(.staleGeneration, operation: lease.file.operation, scope: lease.file.scope)
                }
                guard !Task.isCancelled else {
                    throw ProtectedFileFailure.make(.cancelled, operation: lease.file.operation, scope: lease.file.scope, domain: .cancellation, certainty: .cancelled)
                }
                try admission.validate(RecoveryPhysicalResourceIdentity.from(lease.file), scope: lease.file.scope, storage: .files)
                readLeases.removeValue(forKey: lease.id)
                readLeaseEpoch &+= 1
                rememberSpent(lease.id)
                let root = try rootContext(for: authorization, admission: admission)
                try lock(root.operationLockFD, mode: LOCK_SH, until: lease.deadline, operation: lease.file.operation, scope: lease.file.scope)
                defer { _ = flock(root.operationLockFD, LOCK_UN) }
                let location = try locate(lease.file, root: root)
                defer { location.close() }
                try withVerifiedMapping(lease.file, location: location, until: lease.deadline, using: body)
                guard !Task.isCancelled, !lease.deadline.isExpired(at: clock.now()) else {
                    throw unknownFailure(lease.file.operation, lease.file.scope)
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch let error as ProtectedFilePOSIXError {
            throw normalize(error, operation: lease.file.operation, scope: lease.file.scope)
        } catch {
            throw unknownFailure(lease.file.operation, lease.file.scope)
        }
    }

    func handoffAnisetteExport(
        _ lease: ExportLease, authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) async throws {
        guard lease.owner == .anisette, lease.mode == .encrypted,
              (lease.purpose == .providerRegistryExport && lease.format == .providerRegistry)
                || (lease.purpose == .anisetteHeaderExport && lease.format == .anisetteHeaderConfiguration) else {
            throw ProtectedFileFailure.make(.userRejected, operation: lease.operation, scope: lease.scope)
        }
        let authority = try VaultScope(owner: .anisette, operation: lease.operation, scope: lease.scope,
            generations: lease.generations, allowedActions: [.export], allowedPurposes: [lease.purpose],
            deadline: lease.deadline)
        try exportLeases.claim(lease, authorization: authority, at: clock.now())
        var delivered = false
        do {
            try await withExportOutput(lease, authorization: authorization) { bytes in
                try exportLeases.validateBorrow(lease, at: clock.now())
                try body(bytes)
                delivered = true
            }
        } catch {
            // Cancellation after a confirmed handoff cannot undo it.
            if !delivered { throw error }
        }
    }

    /// Lends a staged output only after the exact ExportLease was claimed by its owner.
    public func withExportOutput(
        _ lease: ExportLease, authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) async throws {
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                try self.withExportOutput(lease, authorization: authorization, admission: admission, using: body)
                guard !Task.isCancelled, !lease.deadline.isExpired(at: clock.now()) else {
                    throw unknownFailure(lease.operation, lease.scope)
                }
            }
        } catch let failure as Failure { throw failure }
        catch let error as ProtectedFilePOSIXError { throw normalize(error, operation: lease.operation, scope: lease.scope) }
        catch { throw unknownFailure(lease.operation, lease.scope) }
    }

    /// The caller holds M17's resource admission across the final identity check and handoff.
    /// No second admission is acquired while a writer is waiting for the first to drain.
    private func withExportOutput(
        _ lease: ExportLease, authorization: FileScope, admission: PrivateStoreResourceAdmission,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let now = clock.now()
        guard authorization.owner == lease.owner,
              authorization.rootID == lease.rootID,
              authorization.operation == lease.operation,
              authorization.scope == lease.scope,
              authorization.generations == lease.generations,
              authorization.allowedActions.contains(.read),
              authorization.scope.installationID == installationID,
              !authorization.deadline.isExpired(at: now),
              !lease.deadline.isExpired(at: now) else {
            throw ProtectedFileFailure.make(.userRejected, operation: lease.operation, scope: lease.scope)
        }
        guard !Task.isCancelled else {
            throw ProtectedFileFailure.make(.cancelled, operation: lease.operation, scope: lease.scope, domain: .cancellation, certainty: .cancelled)
        }
        let target = RecoveryPhysicalResourceIdentity.fromFileOutput(
            owner: lease.owner, rootID: lease.rootID, scope: lease.scope,
            resourceID: lease.stagedOutputID, generations: lease.generations
        )
        try admission.validate(target, scope: lease.scope, storage: .files)
        let root = try rootContext(for: authorization, admission: admission)
        guard let staged = root.stagedReferences[lease.stagedOutputID],
              staged.operation == lease.operation,
              staged.owner == lease.owner,
              staged.rootID == lease.rootID,
              staged.scope == lease.scope,
              staged.generations == lease.generations else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
        try ProtectedFileCommand.read(staged, leaseDeadline: lease.deadline).validate(authorization: authorization, at: now)
        try exportLeases.beginBorrow(lease, at: now)
        defer { exportLeases.finishBorrow(lease) }
        try lock(root.operationLockFD, mode: LOCK_SH, until: lease.deadline, operation: lease.operation, scope: lease.scope)
        defer { _ = flock(root.operationLockFD, LOCK_UN) }
        let location = try locate(staged, root: root)
        defer { location.close() }
        try applyProtection(.complete, path: location.path, descriptor: location.directoryFD, directory: true)
        let dataFD = try openData(location.directoryFD)
        defer { Darwin.close(dataFD) }
        try applyProtection(.complete, path: location.path + "/data", descriptor: dataFD, directory: false)
        try withVerifiedMapping(staged, location: location, until: lease.deadline, using: body)
    }

    func identityRecipientBinding(for request: IdentityProtectedDestinationRequest) throws -> ProtectedIdentityRecipientBinding {
        try request.validate(at: clock.now())
        guard request.destination != .helperTransfer, let recipient = identityRecipient,
              let binding = recipient.binding(for: request.purpose) else {
            throw ProtectedFileFailure.make(.unavailable, operation: request.operation, scope: request.identity.scope)
        }
        guard binding.purpose == request.purpose, binding.destination == request.destination, binding.recipientID == request.recipientID,
              binding.scope == request.identity.scope, binding.generations == request.identity.generations,
              binding.scope.installationID == installationID, binding.rootID != Self.zeroIdentityUUID,
              binding.recipientID != Self.zeroIdentityUUID, !binding.deadline.isExpired(at: clock.now()),
              request.deadline.instant <= binding.deadline.instant else {
            throw ProtectedFileFailure.make(.userRejected, operation: request.operation, scope: request.identity.scope)
        }
        return binding
    }

    /// Reuses the normal protected staging path. Raw bytes never enter the public file API.
    func stageIdentityExport(_ stage: ProtectedFileStage, bytes: Data, authorization: FileScope) async throws -> FileReceipt {
        guard stage.source == .identityExport else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        return try await stageOwnerFile(stage, bytes: bytes, authorization: authorization)
    }

    func stageRegistryFile(_ stage: ProtectedFileStage, bytes: Data, authorization: FileScope) async throws -> FileReceipt {
        guard stage.source == .providerRegistryImport || stage.source == .providerRegistryExport else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        return try await stageOwnerFile(stage, bytes: bytes, authorization: authorization)
    }

    func stageAnisetteHeaderFile(
        _ stage: ProtectedFileStage, bytes: Data, authorization: FileScope
    ) async throws -> FileReceipt {
        guard stage.source == .anisetteHeaderExport else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        return try await stageOwnerFile(stage, bytes: bytes, authorization: authorization)
    }

    func stageDatabaseImage(_ stage: ProtectedFileStage, ciphertext: Data, authorization: FileScope) async throws
        -> FileReceipt {
        guard stage.source == .databaseImageExport else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        return try await stageOwnerFile(stage, bytes: ciphertext, authorization: authorization)
    }

    /// M17 has already fenced the store revision. Borrow the exact output without
    /// acquiring a second resource admission while a writer is waiting to drain.
    func handoffDatabaseImage(
        _ lease: ExportLease, authorization: FileScope, admission: PrivateStoreResourceAdmission,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        guard lease.owner == .diagnostics, lease.purpose == .databaseImageExport,
              lease.format == .databaseImage, lease.mode == .encrypted else {
            throw ProtectedFileFailure.make(.userRejected, operation: lease.operation, scope: lease.scope)
        }
        let authority = try VaultScope(owner: .diagnostics, operation: lease.operation, scope: lease.scope,
            generations: lease.generations, allowedActions: [.export], allowedPurposes: [.databaseImageExport],
            deadline: lease.deadline)
        try exportLeases.claim(lease, authorization: authority, at: clock.now())
        try withExportOutput(lease, authorization: authorization, admission: admission) { bytes in
            try exportLeases.validateBorrow(lease, at: clock.now())
            try body(bytes)
        }
    }

    private func stageOwnerFile(_ stage: ProtectedFileStage, bytes: Data, authorization: FileScope) async throws -> FileReceipt {
        guard stage.source.directStageOwner == authorization.owner, UInt64(bytes.count) == stage.byteCount else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        // Invalidate observations before a write, including writes with an unknown outcome.
        storageEpoch &+= 1
        do {
            return try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                let command = ProtectedFileCommand.stage(stage)
                try validateAgain(command, authorization: authorization)
                try admission.validate(RecoveryPhysicalResourceIdentity.fromFileOutput(owner: authorization.owner,
                    rootID: authorization.rootID, scope: stage.scope, resourceID: stage.id,
                    generations: stage.generations), scope: stage.scope, storage: .files)
                let root = try rootContext(for: authorization, admission: admission)
                return try stageFile(stage, command: command, authorization: authorization, root: root, ownerBytes: bytes)
            }
        } catch let failure as Failure { throw failure }
        catch let error as ProtectedFilePOSIXError { throw normalize(error, operation: stage.operation, scope: stage.scope) }
        catch { throw unknownFailure(stage.operation, stage.scope) }
    }

    func handoffIdentityExport(_ lease: ExportLease, authorization: FileScope,
        request: IdentityProtectedDestinationRequest, binding: ProtectedIdentityRecipientBinding,
        admission: PrivateStoreResourceAdmission) throws -> ProtectedIdentityDelivery {
        guard let recipient = identityRecipient, try identityRecipientBinding(for: request) == binding,
              binding.rootID == lease.rootID, lease.recipientID == binding.recipientID,
              lease.destination == binding.destination, lease.operation == request.operation,
              lease.scope == request.identity.scope, lease.generations == request.identity.generations,
              lease.purpose == request.purpose.protectionPurpose,
              lease.format == .pkcs12Identity, lease.mode == .encrypted else {
            throw ProtectedFileFailure.make(.userRejected, operation: lease.operation, scope: lease.scope)
        }
        var result: ProtectedIdentityDelivery?
        do {
            try withExportOutput(lease, authorization: authorization, admission: admission) { bytes in
                try request.validate(at: clock.now())
                // Readback can take time. Recheck the composition binding at the last
                // reversible boundary before entering the protected recipient.
                guard try identityRecipientBinding(for: request) == binding else {
                    throw ProtectedFileFailure.make(.staleGeneration, operation: lease.operation, scope: lease.scope)
                }
                try exportLeases.validateBorrow(lease, at: clock.now())
                // The recipient is entered once, after the lease has been atomically claimed and
                // the staged bytes verified. An exception after entry cannot prove non-delivery.
                do { result = try recipient.deliver(bytes, request: request) }
                catch { result = .unknown(unknownFailure(lease.operation, lease.scope)) }
                if let code = fault?(.identityHandoffReadback) { throw ProtectedFilePOSIXError(code) }
            }
        } catch {
            // A post-callback file check cannot undo a recipient's observed outcome.
            if let result { return result }
            throw error
        }
        return result ?? .unknown(unknownFailure(lease.operation, lease.scope))
    }

    private static let zeroIdentityUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private func stageFile(
        _ stage: ProtectedFileStage,
        command: ProtectedFileCommand,
        authorization: FileScope,
        root: ProtectedFileRootContext,
        ownerBytes: Data? = nil
    ) throws -> FileReceipt {
        guard stage.byteCount <= maximumBytes else {
            throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
        }
        try lock(root.operationLockFD, mode: LOCK_EX, until: stage.deadline, operation: stage.operation, scope: stage.scope)
        defer { _ = flock(root.operationLockFD, LOCK_UN) }
        try validateAgain(command, authorization: authorization)
        let reference = try ProtectedFileReference(
            id: stage.id, rootID: authorization.rootID, owner: authorization.owner,
            operation: stage.operation, scope: stage.scope, generations: stage.generations,
            digest: stage.digest, byteCount: stage.byteCount, revision: 1
        )
        if let existing = try locateIfPresent(reference, root: root) {
            defer { existing.close() }
            try withVerifiedMapping(reference, location: existing, until: stage.deadline) { _ in }
            root.stagedReferences[reference.id] = reference
            return try makeReceipt(command, authorization: authorization, .staged(reference))
        }

        let excluded = try backupPolicy(for: stage.source, root: root)
        let sessionName = sessionID.uuidString.lowercased()
        let sessionFD = try ensureDirectory(root.stagingFD, name: sessionName)
        defer { Darwin.close(sessionFD) }
        let sessionPath = root.stagingPath + "/" + sessionName
        let tempName = ".tmp-" + UUID().uuidString.lowercased()
        let candidateName = reference.id.uuidString.lowercased() + ".candidate"
        guard mkdirat(sessionFD, tempName, 0o700) == 0 else { throw ProtectedFilePOSIXError(errno) }
        let tempFD = try openDirectory(sessionFD, name: tempName)
        defer { Darwin.close(tempFD) }
        let tempPath = sessionPath + "/" + tempName
        do {
            try applyDirectoryPolicy(path: tempPath, descriptor: tempFD, excludedFromBackup: true)
            var dataFD: Int32? = try createFile(tempFD, name: "data")
            let dataPath = tempPath + "/data"
            var hasher = SHA256()
            var written: UInt64 = 0
            do {
                guard let descriptor = dataFD else { throw ProtectedFilePOSIXError(EBADF) }
                try streamSource(stage.source, authorization: authorization, stage: stage, root: root, ownerBytes: ownerBytes, into: descriptor, hasher: &hasher, byteCount: &written)
                guard written == stage.byteCount else { throw ProtectedFilePOSIXError(EINVAL) }
                let digest = try SHA256Digest(bytes: Data(hasher.finalize()))
                guard digest == stage.digest else { throw ProtectedFilePOSIXError(EBADMSG) }
                if let code = fault?(.fileSync) { throw ProtectedFilePOSIXError(code) }
                guard fsync(descriptor) == 0 else { throw ProtectedFilePOSIXError(errno) }
                try applyProtection(.completeUntilFirstUserAuthentication, path: dataPath, descriptor: descriptor, directory: false)
                // Staging is always excluded from backup. A false per-file value cannot override
                // the excluded staging ancestor; the final policy is applied after promotion
                // moves the object into the non-excluded objects directory.
                try applyBackupExclusion(true, path: dataPath)
                guard fsync(descriptor) == 0 else { throw ProtectedFilePOSIXError(errno) }
                let closedDescriptor = descriptor
                dataFD = nil
                let closeResult = Darwin.close(closedDescriptor)
                guard closeResult == 0 else { throw ProtectedFilePOSIXError(errno) }
                if let code = fault?(.descriptorClose) { throw ProtectedFilePOSIXError(code) }
            } catch {
                if let descriptor = dataFD {
                    _ = Darwin.close(descriptor)
                    dataFD = nil
                }
                throw error
            }
            try writeBinding(ProtectedFileBinding(reference: reference, excludedFromBackup: excluded), directoryFD: tempFD)
            if let code = fault?(.directorySync) { throw ProtectedFilePOSIXError(code) }
            guard fsync(tempFD) == 0, fsync(sessionFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
            try validateAgain(command, authorization: authorization)
            if let code = fault?(.rename) { throw ProtectedFilePOSIXError(code) }
            guard renameatx_np(sessionFD, tempName, sessionFD, candidateName, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                if code == EEXIST, let existing = try locateIfPresent(reference, root: root) {
                    defer { existing.close() }
                    // EEXIST only establishes that a directory occupies the candidate name.
                    // Binding metadata is not proof that its bytes still match this reference.
                    // Keep the opened directory descriptor and verify the named object and
                    // payload before acknowledging the idempotent stage.
                    try withVerifiedMapping(reference, location: existing, until: stage.deadline) { _ in }
                    removeTemporary(sessionFD: sessionFD, tempName: tempName)
                    root.stagedReferences[reference.id] = reference
                    return try makeReceipt(command, authorization: authorization, .staged(reference))
                }
                throw ProtectedFilePOSIXError(code)
            }
            root.stagedReferences[reference.id] = reference
            stageSessionByID[reference.id] = sessionID
            do {
                guard fsync(sessionFD) == 0 else {
                    return try makeReceipt(command, authorization: authorization,
                                           .unknown(unknownFailure(stage.operation, stage.scope, errno)))
                }
                return try makeReceipt(command, authorization: authorization, .staged(reference))
            } catch let failure as Failure where failure.code == .cancelled {
                // Publication has crossed rename. A cancelled receipt cannot prove that
                // the candidate is absent, so preserve its exact operation for recovery.
                throw unknownFailure(stage.operation, stage.scope)
            }
        } catch {
            removeTemporary(sessionFD: sessionFD, tempName: tempName)
            throw error
        }
    }

    private func promote(
        _ file: ProtectedFileReference,
        expectedRevision: UInt64,
        command: ProtectedFileCommand,
        authorization: FileScope,
        root: ProtectedFileRootContext
    ) throws -> FileReceipt {
        try lock(root.operationLockFD, mode: LOCK_EX, until: authorization.deadline, operation: file.operation, scope: file.scope)
        defer { _ = flock(root.operationLockFD, LOCK_UN) }
        try validateAgain(command, authorization: authorization)
        guard file.revision == 1, expectedRevision == 1 else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: file.operation, scope: file.scope)
        }
        let promoted = try makeReference(file, revision: 2)
        let destination = file.id.uuidString.lowercased() + ".r2"
        if let existing = try openDirectoryIfPresent(root.objectsFD, name: destination) {
            defer { Darwin.close(existing) }
            let binding = try readBinding(existing)
            guard binding.reference == promoted else {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope)))
            }
            let location = ProtectedFileLocation(directoryFD: existing, parentFD: root.objectsFD, name: destination, path: root.objectsPath + "/" + destination, ownsParent: false)
            do {
                try withVerifiedMapping(promoted, location: location, until: authorization.deadline) { _ in }
                try applyPromotedBackupPolicy(binding, location: location)
            } catch {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope)))
            }
            root.stagedReferences.removeValue(forKey: file.id)
            stageSessionByID.removeValue(forKey: file.id)
            return try makeReceipt(command, authorization: authorization, .promoted(promoted))
        }
        guard let candidate = try locateIfPresent(file, root: root) else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: file.operation, scope: file.scope)
        }
        defer { candidate.close() }
        var binding = try readBinding(candidate.directoryFD)
        if binding.reference == file {
            try withVerifiedMapping(file, location: candidate, until: authorization.deadline) { _ in }
            binding = ProtectedFileBinding(reference: promoted, excludedFromBackup: binding.excludedFromBackup)
            try writeBinding(binding, directoryFD: candidate.directoryFD)
        } else if binding.reference != promoted {
            throw ProtectedFileFailure.make(.integrityFailure, operation: file.operation, scope: file.scope)
        }
        var dataFD: Int32? = try openData(candidate.directoryFD)
        defer { if let dataFD { _ = Darwin.close(dataFD) } }
        guard let descriptor = dataFD else { throw ProtectedFilePOSIXError(EBADF) }
        try applyProtection(.completeUntilFirstUserAuthentication, path: candidate.path + "/data", descriptor: descriptor, directory: false)
        dataFD = nil
        let closeResult = Darwin.close(descriptor)
        guard closeResult == 0 else { throw ProtectedFilePOSIXError(errno) }
        if let code = fault?(.descriptorClose) { throw ProtectedFilePOSIXError(code) }
        try validateAgain(command, authorization: authorization)
        if let code = fault?(.rename) { throw ProtectedFilePOSIXError(code) }
        guard renameatx_np(candidate.parentFD, candidate.name, root.objectsFD, destination, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST, let raced = try openDirectoryIfPresent(root.objectsFD, name: destination) {
                defer { Darwin.close(raced) }
                let racedBinding = try readBinding(raced)
                if racedBinding.reference == promoted {
                    let location = ProtectedFileLocation(directoryFD: raced, parentFD: root.objectsFD, name: destination, path: root.objectsPath + "/" + destination, ownsParent: false)
                    do {
                        try withVerifiedMapping(promoted, location: location, until: authorization.deadline) { _ in }
                        try applyPromotedBackupPolicy(racedBinding, location: location)
                        root.stagedReferences.removeValue(forKey: file.id)
                        stageSessionByID.removeValue(forKey: file.id)
                        return try makeReceipt(command, authorization: authorization, .promoted(promoted))
                    } catch {
                        return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope)))
                    }
                }
            }
            throw ProtectedFilePOSIXError(code)
        }
        if let code = fault?(.afterRename) {
            return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope, code)))
        }
        if Task.isCancelled {
            // Domain command validation rejects receipts from cancelled tasks. Once rename may
            // have committed, propagate the typed unknown outcome directly instead of disguising
            // it as a pre-effect cancellation.
            throw unknownFailure(file.operation, file.scope)
        }
        do {
            let promotedLocation = ProtectedFileLocation(directoryFD: candidate.directoryFD, parentFD: root.objectsFD, name: destination, path: root.objectsPath + "/" + destination, ownsParent: false)
            try applyPromotedBackupPolicy(binding, location: promotedLocation)
        } catch {
            // rename has committed the candidate. Until final backup policy is verified, report
            // an unknown effect; a retry reconciles this exact destination and completes policy.
            return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope)))
        }
        if let code = fault?(.directorySync) {
            return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope, code)))
        }
        guard fsync(candidate.parentFD) == 0, fsync(root.objectsFD) == 0 else {
            return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(file.operation, file.scope, errno)))
        }
        root.stagedReferences.removeValue(forKey: file.id)
        stageSessionByID.removeValue(forKey: file.id)
        return try makeReceipt(command, authorization: authorization, .promoted(promoted))
    }

    private func issueReadLease(
        _ file: ProtectedFileReference,
        requestedDeadline: MonotonicDeadline,
        command: ProtectedFileCommand,
        authorization: FileScope,
        root: ProtectedFileRootContext
    ) throws -> FileReceipt {
        try lock(root.operationLockFD, mode: LOCK_SH, until: requestedDeadline, operation: file.operation, scope: file.scope)
        defer { _ = flock(root.operationLockFD, LOCK_UN) }
        try validateAgain(command, authorization: authorization)
        let now = clock.now()
        pruneReadLeases(at: now)
        guard readLeases.count < Self.maximumReadLeases else {
            throw ProtectedFileFailure.make(.unavailable, operation: file.operation, scope: file.scope)
        }
        guard let location = try locateIfPresent(file, root: root) else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: file.operation, scope: file.scope)
        }
        defer { location.close() }
        try withVerifiedMapping(file, location: location, until: requestedDeadline) { _ in }
        let cap = try now.advanced(byNanoseconds: Self.maximumLeaseDurationNanoseconds)
        let deadline = MonotonicDeadline(instant: min(requestedDeadline.instant, min(authorization.deadline.instant, cap)))
        let lease = try ProtectedFileReadLease(id: UUID(), file: file, deadline: deadline, issuedAt: now)
        guard readLeases[lease.id] == nil else {
            throw ProtectedFileFailure.make(.invariantViolation, operation: file.operation, scope: file.scope)
        }
        readLeases[lease.id] = lease
        readLeaseEpoch &+= 1
        return try makeReceipt(command, authorization: authorization, .readLease(lease))
    }

    private func remove(
        _ file: ProtectedFileReference,
        expectedRevision: UInt64,
        command: ProtectedFileCommand,
        authorization: FileScope,
        root: ProtectedFileRootContext,
        cleanup: Bool
    ) throws -> FileReceipt {
        let operation = command.operation
        try lock(root.operationLockFD, mode: LOCK_EX, until: authorization.deadline, operation: operation, scope: file.scope)
        defer { _ = flock(root.operationLockFD, LOCK_UN) }
        try validateAgain(command, authorization: authorization)
        let cleanupRevisionIsSupported: Bool
        switch command {
        case .cleanupStage(_, _):
            cleanupRevisionIsSupported = file.revision == 1
        case .cleanup(_, _, _):
            cleanupRevisionIsSupported = true
        default:
            cleanupRevisionIsSupported = false
        }
        guard expectedRevision == file.revision, !cleanup || cleanupRevisionIsSupported else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: operation, scope: file.scope)
        }
        let action = cleanup ? "cleaned" : "removed"
        let cleanupAttempt: OperationIdentity?
        if case .cleanup(_, let attempt, _) = command { cleanupAttempt = attempt }
        else { cleanupAttempt = nil }
        let markerName = try tombstoneName(file, action: action, attempt: cleanupAttempt, terminal: false)
        let trashName = markerName + ".trash"
        let markerData = try tombstoneData(file, action: action, attempt: cleanupAttempt)
        let existingMarker = try readFileIfPresent(root.tombstonesFD, name: markerName, maximumBytes: 4_096)
        if let existingMarker, existingMarker != markerData {
            throw ProtectedFileFailure.make(.integrityFailure, operation: operation, scope: file.scope)
        }
        if existingMarker == nil {
            guard let location = try locateIfPresent(file, root: root) else {
                throw ProtectedFileFailure.make(.staleGeneration, operation: operation, scope: file.scope)
            }
            defer { location.close() }
            guard try readBinding(location.directoryFD).reference == file else {
                throw ProtectedFileFailure.make(.integrityFailure, operation: operation, scope: file.scope)
            }
            guard try directoryNames(root.tombstonesFD).filter({ $0 != "." && $0 != ".." }).count < Self.maximumTombstones else {
                throw ProtectedFileFailure.make(.unavailable, operation: operation, scope: file.scope)
            }
            try writeExclusiveFile(root.tombstonesFD, name: markerName, data: markerData)
            guard fsync(root.tombstonesFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
            if let code = fault?(.remove) { throw ProtectedFilePOSIXError(code) }
            guard renameatx_np(location.parentFD, location.name, root.tombstonesFD, trashName, UInt32(RENAME_EXCL)) == 0 else {
                throw ProtectedFilePOSIXError(errno)
            }
            guard fsync(location.parentFD) == 0, fsync(root.tombstonesFD) == 0 else {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(operation, file.scope, errno)))
            }
        } else if let trash = try openDirectoryIfPresent(root.tombstonesFD, name: trashName) {
            defer { Darwin.close(trash) }
            guard try readBinding(trash).reference == file else {
                throw ProtectedFileFailure.make(.integrityFailure, operation: operation, scope: file.scope)
            }
        } else if let location = try locateIfPresent(file, root: root) {
            // The original effect did not finish; a still-present target may be retired by this retry.
            defer { location.close() }
            guard try readBinding(location.directoryFD).reference == file,
                  renameatx_np(location.parentFD, location.name, root.tombstonesFD, trashName, UInt32(RENAME_EXCL)) == 0 else {
                throw ProtectedFilePOSIXError(errno == 0 ? EBADMSG : errno)
            }
            guard fsync(location.parentFD) == 0, fsync(root.tombstonesFD) == 0 else {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(operation, file.scope, errno)))
            }
        }
        if let trash = try openDirectoryIfPresent(root.tombstonesFD, name: trashName) {
            defer { Darwin.close(trash) }
            do {
                try destroyRecordDirectory(trash, parentFD: root.tombstonesFD, name: trashName)
            } catch {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(operation, file.scope)))
            }
            guard fsync(root.tombstonesFD) == 0 else {
                return try makeReceipt(command, authorization: authorization, .unknown(unknownFailure(operation, file.scope, errno)))
            }
        }
        if let cleanupAttempt {
            let terminalName = try tombstoneName(file, action: action, attempt: cleanupAttempt, terminal: true)
            let terminalMarker = try readFileIfPresent(root.tombstonesFD, name: terminalName, maximumBytes: 4_096)
            guard terminalMarker == nil || terminalMarker == markerData else {
                throw ProtectedFileFailure.make(.integrityFailure, operation: operation, scope: file.scope)
            }
            if terminalMarker == nil {
                guard try directoryNames(root.tombstonesFD).filter({ $0 != "." && $0 != ".." }).count < Self.maximumTombstones else {
                    return try makeReceipt(command, authorization: authorization,
                                           .unknown(unknownFailure(operation, file.scope)))
                }
                try writeExclusiveFile(root.tombstonesFD, name: terminalName, data: markerData)
                guard fsync(root.tombstonesFD) == 0 else {
                    return try makeReceipt(command, authorization: authorization,
                                           .unknown(unknownFailure(operation, file.scope, errno)))
                }
            }
        }
        if cleanup {
            root.stagedReferences.removeValue(forKey: file.id)
            stageSessionByID.removeValue(forKey: file.id)
            return try makeReceipt(command, authorization: authorization, .cleaned(file))
        }
        return try makeReceipt(command, authorization: authorization, .removed(file))
    }

    private func destroyRecordDirectory(_ directoryFD: Int32, parentFD: Int32, name: String) throws {
        for child in ["data", "binding"] {
            guard try entryType(directoryFD, name: child) == S_IFREG else { throw ProtectedFilePOSIXError(ELOOP) }
            if let code = fault?(.unlink) { throw ProtectedFilePOSIXError(code) }
            guard unlinkat(directoryFD, child, 0) == 0 else { throw ProtectedFilePOSIXError(errno) }
        }
        guard unlinkat(parentFD, name, AT_REMOVEDIR) == 0 else { throw ProtectedFilePOSIXError(errno) }
    }

    private func streamSource(
        _ source: ProtectedFileSource,
        authorization: FileScope,
        stage: ProtectedFileStage,
        root: ProtectedFileRootContext,
        ownerBytes: Data?,
        into descriptor: Int32,
        hasher: inout SHA256,
        byteCount: inout UInt64
    ) throws {
        let receive: (UnsafeRawBufferPointer) throws -> Void = { bytes in
            guard !Task.isCancelled else {
                throw ProtectedFileFailure.make(.cancelled, operation: stage.operation, scope: stage.scope, domain: .cancellation, certainty: .cancelled)
            }
            guard !stage.deadline.isExpired(at: self.clock.now()) else {
                throw ProtectedFileFailure.make(.deadlineExceeded, operation: stage.operation, scope: stage.scope)
            }
            if bytes.isEmpty { return }
            let (next, overflow) = byteCount.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow, next <= self.maximumBytes, next <= stage.byteCount,
                  let address = bytes.baseAddress else {
                throw ProtectedFileFailure.make(.invalidInput, operation: stage.operation, scope: stage.scope)
            }
            if let code = self.fault?(.write) { throw ProtectedFilePOSIXError(code) }
            if let code = self.fault?(.partialWrite) {
                let partialCount = max(1, bytes.count / 2)
                try Self.writeAll(UnsafeRawBufferPointer(start: address, count: partialCount), to: descriptor)
                throw ProtectedFilePOSIXError(code)
            }
            try Self.writeAll(bytes, to: descriptor)
            hasher.update(data: Data(bytes: address, count: bytes.count))
            byteCount = next
        }
        switch source {
        case .identityExport, .providerRegistryImport, .providerRegistryExport, .anisetteHeaderExport,
             .databaseImageExport:
            guard source.directStageOwner == authorization.owner, let ownerBytes else {
                throw ProtectedFileFailure.make(.userRejected, operation: stage.operation, scope: stage.scope)
            }
            try ownerBytes.withUnsafeBytes(receive)
        case .existing(let file):
            guard file.rootID == authorization.rootID, file.owner == authorization.owner,
                  file.scope == authorization.scope, file.generations == authorization.generations else {
                throw ProtectedFileFailure.make(.userRejected, operation: stage.operation, scope: stage.scope)
            }
            guard let location = try locateIfPresent(file, root: root) else {
                throw ProtectedFileFailure.make(.staleGeneration, operation: stage.operation, scope: stage.scope)
            }
            defer { location.close() }
            try withVerifiedMapping(file, location: location, until: stage.deadline, using: receive)
        case .artifact, .backup, .transfer:
            guard let sourceAccess else {
                throw ProtectedFileFailure.make(.unavailable, operation: stage.operation, scope: stage.scope)
            }
            try sourceAccess.withProtectedFileSource(source, authorization: authorization, using: receive)
        }
        guard byteCount == stage.byteCount else {
            throw ProtectedFileFailure.make(.integrityFailure, operation: stage.operation, scope: stage.scope)
        }
    }

    private func rootContext(for authorization: FileScope, admission: PrivateStoreResourceAdmission) throws -> ProtectedFileRootContext {
        guard authorization.scope.installationID == installationID else {
            throw ProtectedFileFailure.make(.userRejected, operation: authorization.operation, scope: authorization.scope)
        }
        let encodedBinding = try rootBinding(authorization)
        let digest = Data(SHA256.hash(data: encodedBinding)).map { String(format: "%02x", $0) }.joined()
        if let cached = roots[digest] { return cached }
        let path = baseURL
            .appendingPathComponent("i-" + installationID.rawValue.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(authorization.owner.rawValue, isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true).path
        let rootFD = try secureCreateDirectoryTree(path)
        var opened: [Int32] = [rootFD]
        var operationLockFD: Int32?
        var operationLockHeld = false
        do {
            try establishRootBinding(rootFD, expected: Data(SHA256.hash(data: encodedBinding)))
            let openedOperationLockFD = try createOrOpenFile(
                rootFD,
                name: "operation.lock",
                mode: 0o600
            )
            operationLockFD = openedOperationLockFD
            opened.append(openedOperationLockFD)
            if let code = fault?(.recoveryLockAttempt) { throw ProtectedFilePOSIXError(code) }
            try lock(
                openedOperationLockFD,
                mode: LOCK_EX,
                until: authorization.deadline,
                operation: authorization.operation,
                scope: authorization.scope
            )
            operationLockHeld = true
            if let code = fault?(.recoveryLockAcquired) { throw ProtectedFilePOSIXError(code) }

            // Hold the root-specific lock while applying directory policy, creating session
            // state and recovering abandoned sessions. Concurrent initializers must not
            // mutate the same root's filesystem metadata while a peer is opening its lock.
            try applyDirectoryPolicy(path: path, descriptor: rootFD, excludedFromBackup: false)
            let stagingFD = try ensureDirectory(rootFD, name: "staging"); opened.append(stagingFD)
            let objectsFD = try ensureDirectory(rootFD, name: "objects"); opened.append(objectsFD)
            let sessionsFD = try ensureDirectory(rootFD, name: "sessions"); opened.append(sessionsFD)
            let tombstonesFD = try ensureDirectory(rootFD, name: "tombstones"); opened.append(tombstonesFD)
            let stagingPath = path + "/staging"
            let objectsPath = path + "/objects"
            let sessionsPath = path + "/sessions"
            let tombstonesPath = path + "/tombstones"
            try applyDirectoryPolicy(path: stagingPath, descriptor: stagingFD, excludedFromBackup: true)
            try applyDirectoryPolicy(path: objectsPath, descriptor: objectsFD, excludedFromBackup: false)
            try applyDirectoryPolicy(path: sessionsPath, descriptor: sessionsFD, excludedFromBackup: true)
            try applyDirectoryPolicy(path: tombstonesPath, descriptor: tombstonesFD, excludedFromBackup: true)

            // Serialize session creation with recovery. In particular, an orphan-lock scan
            // must not unlink a just-created session lock before its staging directory exists.
            let currentSession = sessionID.uuidString.lowercased()
            let sessionLockFD = try createOrOpenFile(
                sessionsFD,
                name: currentSession + ".lock",
                mode: 0o600
            ); opened.append(sessionLockFD)
            guard flock(sessionLockFD, LOCK_EX | LOCK_NB) == 0 else { throw ProtectedFilePOSIXError(errno) }
            let currentSessionFD = try ensureDirectory(stagingFD, name: currentSession); opened.append(currentSessionFD)
            try applyDirectoryPolicy(path: stagingPath + "/" + currentSession, descriptor: currentSessionFD, excludedFromBackup: true)
            if !admission.hasProtectedFileReservations {
                // The legacy session sweep can touch any candidate in the root, including
                // candidates without a complete binding. Preserve them while files are fenced.
                try recoverAbandonedStages(stagingFD: stagingFD, sessionsFD: sessionsFD, currentSession: currentSession,
                                           preserving: admission.preservedBackupCandidates(in: authorization))
            }
            let context = ProtectedFileRootContext(
                key: digest, path: path, rootFD: rootFD, stagingFD: stagingFD, objectsFD: objectsFD,
                sessionsFD: sessionsFD, tombstonesFD: tombstonesFD, operationLockFD: openedOperationLockFD,
                sessionLockFD: sessionLockFD, currentSessionFD: currentSessionFD,
                stagingPath: stagingPath, objectsPath: objectsPath, sessionsPath: sessionsPath,
                tombstonesPath: tombstonesPath, currentSession: currentSession,
                bindingRootID: authorization.rootID, bindingOwner: authorization.owner,
                bindingScope: authorization.scope, bindingGenerations: authorization.generations
            )
            guard flock(openedOperationLockFD, LOCK_UN) == 0 else { throw ProtectedFilePOSIXError(errno) }
            operationLockHeld = false
            opened.removeAll()
            roots[digest] = context
            rootOrder.append(digest)
            while rootOrder.count > Self.maximumRootContexts { roots.removeValue(forKey: rootOrder.removeFirst()) }
            return context
        } catch {
            if operationLockHeld, let operationLockFD {
                _ = flock(operationLockFD, LOCK_UN)
                operationLockHeld = false
            }
            opened.forEach { _ = Darwin.close($0) }
            throw error
        }
    }

    /// Opens an already initialized root exclusively for reconciliation. Unlike rootContext(),
    /// this path never creates, repairs, chmods, or caches filesystem state. The shared lock
    /// fences the bounded marker and target readback against an in-process or cross-process
    /// removal while the returned context is alive.
    private func observationalRootContext(
        for authorization: FileScope,
        requiringStaging: Bool
    ) throws -> ProtectedFileRootContext {
        guard authorization.scope.installationID == installationID else {
            throw ProtectedFileFailure.make(.userRejected, operation: authorization.operation, scope: authorization.scope)
        }
        let encodedBinding = try rootBinding(authorization)
        let bindingDigest = Data(SHA256.hash(data: encodedBinding))
        let rootName = bindingDigest.map { String(format: "%02x", $0) }.joined()
        let path = baseURL
            .appendingPathComponent("i-" + installationID.rawValue.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(authorization.owner.rawValue, isDirectory: true)
            .appendingPathComponent(rootName, isDirectory: true).path
        guard let rootFD = try openDirectoryTreeIfPresent(path) else {
            throw ProtectedFilePOSIXError(ENOENT)
        }

        var opened: [Int32] = [rootFD]
        var operationLockHeld = false
        do {
            try validatePrivateDirectory(rootFD)
            let operationLockFD = openat(rootFD, "operation.lock", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard operationLockFD >= 0 else { throw ProtectedFilePOSIXError(errno) }
            opened.append(operationLockFD)
            try validatePrivateFileDescriptor(operationLockFD)
            try lock(
                operationLockFD, mode: LOCK_SH, until: authorization.deadline,
                operation: authorization.operation, scope: authorization.scope
            )
            operationLockHeld = true
            guard try readPrivateMetadataFile(rootFD, name: "root.binding", maximumBytes: 64) == bindingDigest else {
                throw ProtectedFilePOSIXError(EBADMSG)
            }

            let objectsFD = try openExistingPrivateDirectory(rootFD, name: "objects")
            opened.append(objectsFD)
            let tombstonesFD = try openExistingPrivateDirectory(rootFD, name: "tombstones")
            opened.append(tombstonesFD)
            let stagingFD: Int32
            if requiringStaging {
                stagingFD = try openExistingPrivateDirectory(rootFD, name: "staging")
                opened.append(stagingFD)
            } else {
                stagingFD = -1
            }

            let context = ProtectedFileRootContext(
                key: rootName, path: path, rootFD: rootFD, stagingFD: stagingFD, objectsFD: objectsFD,
                sessionsFD: -1, tombstonesFD: tombstonesFD, operationLockFD: operationLockFD,
                sessionLockFD: -1, currentSessionFD: -1, stagingPath: path + "/staging",
                objectsPath: path + "/objects", sessionsPath: path + "/sessions",
                tombstonesPath: path + "/tombstones", currentSession: "",
                bindingRootID: authorization.rootID, bindingOwner: authorization.owner,
                bindingScope: authorization.scope, bindingGenerations: authorization.generations,
                isObservational: true, observationLockHeld: true
            )
            operationLockHeld = false
            opened.removeAll()
            return context
        } catch {
            if operationLockHeld, let operationLockFD = opened.dropFirst().first {
                _ = flock(operationLockFD, LOCK_UN)
            }
            opened.reversed().forEach { _ = Darwin.close($0) }
            throw error
        }
    }

    private func openExistingPrivateDirectory(_ parentFD: Int32, name: String) throws -> Int32 {
        guard let fd = try openDirectoryIfPresent(parentFD, name: name) else {
            throw ProtectedFilePOSIXError(ENOENT)
        }
        do {
            try validateDirectoryEntry(fd, parentFD: parentFD, name: name)
            try validatePrivateDirectory(fd)
            return fd
        } catch {
            _ = Darwin.close(fd)
            throw error
        }
    }


    private func recoverAbandonedStages(
        stagingFD: Int32, sessionsFD: Int32, currentSession: String, preserving candidates: Set<UUID>
    ) throws {
        let staleSessions = try directoryNames(stagingFD).filter { UUID(uuidString: $0) != nil && $0 != currentSession }
        for session in staleSessions {
            let lockName = session + ".lock"
            let sessionLock = openat(sessionsFD, lockName, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            guard sessionLock >= 0 else {
                // A live session always creates and locks its lockfile before creating the
                // staging directory. A missing lock therefore cannot authorize deletion.
                throw ProtectedFilePOSIXError(errno == ENOENT ? EBADMSG : errno)
            }
            defer {
                _ = flock(sessionLock, LOCK_UN)
                _ = Darwin.close(sessionLock)
            }
            try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
            if flock(sessionLock, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EWOULDBLOCK || code == EAGAIN { continue }
                throw ProtectedFilePOSIXError(code)
            }
            try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
            if let code = fault?(.recoverySessionLockAcquired) { throw ProtectedFilePOSIXError(code) }
            // A test fault may model an adversarial lock-path replacement at the exact
            // ownership boundary. Never proceed if the descriptor no longer names the lock.
            try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)

            guard let sessionFD = try openDirectoryIfPresent(stagingFD, name: session) else { continue }
            defer { Darwin.close(sessionFD) }
            try validateDirectoryEntry(sessionFD, parentFD: stagingFD, name: session)
            var hasRetainedCandidate = false
            for candidate in try directoryNames(sessionFD) where candidate != "." && candidate != ".." {
                guard isRecoverableStageDirectory(candidate) else { throw ProtectedFilePOSIXError(EBADMSG) }
                if candidate.hasSuffix(".candidate"),
                   let id = UUID(uuidString: String(candidate.dropLast(".candidate".count))), candidates.contains(id) {
                    hasRetainedCandidate = true
                    continue
                }
                try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
                guard try entryType(sessionFD, name: candidate) == S_IFDIR else { throw ProtectedFilePOSIXError(ELOOP) }
                let candidateFD = try openDirectory(sessionFD, name: candidate)
                defer { Darwin.close(candidateFD) }
                try validateDirectoryEntry(candidateFD, parentFD: sessionFD, name: candidate)
                for child in try directoryNames(candidateFD) where child != "." && child != ".." {
                    guard isRecoverableStageChild(child), try entryType(candidateFD, name: child) == S_IFREG else {
                        throw ProtectedFilePOSIXError(ELOOP)
                    }
                    try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
                    try validateRegularFileEntry(candidateFD, name: child)
                if let code = fault?(.cleanup) { throw ProtectedFilePOSIXError(code) }
                guard unlinkat(candidateFD, child, 0) == 0 else { throw ProtectedFilePOSIXError(errno) }
                }
                try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
                if let code = fault?(.cleanup) { throw ProtectedFilePOSIXError(code) }
                guard unlinkat(sessionFD, candidate, AT_REMOVEDIR) == 0 else { throw ProtectedFilePOSIXError(errno) }
            }
            try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
            guard fsync(sessionFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
            if hasRetainedCandidate { continue }
            try validateDirectoryEntry(sessionFD, parentFD: stagingFD, name: session)
            if let code = fault?(.recoverySessionRemoval) { throw ProtectedFilePOSIXError(code) }
            guard unlinkat(stagingFD, session, AT_REMOVEDIR) == 0,
                  fsync(stagingFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
            // The lock remains held until all artifacts and the session directory are
            // removed and synchronized. The root operation lock serializes any new recovery
            // attempt while this final name is removed.
            try validateRecoveryLock(sessionLock, name: lockName, sessionsFD: sessionsFD)
            guard unlinkat(sessionsFD, lockName, 0) == 0,
                  fsync(sessionsFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
        }
        try removeOrphanRecoveryLocks(stagingFD: stagingFD, sessionsFD: sessionsFD)
    }

    private func removeOrphanRecoveryLocks(stagingFD: Int32, sessionsFD: Int32) throws {
        let stagedSessions = Set(try directoryNames(stagingFD).filter { UUID(uuidString: $0) != nil })
        for lockName in try directoryNames(sessionsFD) where lockName.hasSuffix(".lock") {
            let session = String(lockName.dropLast(".lock".count))
            guard let uuid = UUID(uuidString: session), uuid.uuidString.lowercased() == session,
                  !stagedSessions.contains(session) else { continue }
            let fd = openat(sessionsFD, lockName, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 {
                if errno == ENOENT { continue }
                throw ProtectedFilePOSIXError(errno)
            }
            defer {
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            try validateRecoveryLock(fd, name: lockName, sessionsFD: sessionsFD)
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EWOULDBLOCK || code == EAGAIN { continue }
                throw ProtectedFilePOSIXError(code)
            }
            try validateRecoveryLock(fd, name: lockName, sessionsFD: sessionsFD)
            if let recreatedSession = try openDirectoryIfPresent(stagingFD, name: session) {
                Darwin.close(recreatedSession)
                throw ProtectedFilePOSIXError(EBUSY)
            }
            try validateRecoveryLock(fd, name: lockName, sessionsFD: sessionsFD)
            if let code = fault?(.cleanup) { throw ProtectedFilePOSIXError(code) }
            guard unlinkat(sessionsFD, lockName, 0) == 0,
                  fsync(sessionsFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
        }
    }

    private func validateRecoveryLock(_ fd: Int32, name: String, sessionsFD: Int32) throws {
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(sessionsFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_nlink == 1,
              opened.st_uid == geteuid(),
              (opened.st_mode & 0o077) == 0 else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
    }

    private func validateDirectoryEntry(_ fd: Int32, parentFD: Int32, name: String) throws {
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFDIR,
              opened.st_uid == geteuid() else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
    }

    private func validateRegularFileEntry(_ parentFD: Int32, name: String) throws {
        var named = stat()
        guard fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard (named.st_mode & S_IFMT) == S_IFREG,
              named.st_nlink == 1,
              named.st_uid == geteuid() else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
    }

    private func isRecoverableStageDirectory(_ name: String) -> Bool {
        if name.hasPrefix(".tmp-") {
            let value = String(name.dropFirst(".tmp-".count))
            return UUID(uuidString: value)?.uuidString.lowercased() == value
        }
        guard name.hasSuffix(".candidate") else { return false }
        let value = String(name.dropLast(".candidate".count))
        return UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private func isRecoverableStageChild(_ name: String) -> Bool {
        if name == "data" || name == "binding" { return true }
        guard name.hasPrefix(".binding-") else { return false }
        let value = String(name.dropFirst(".binding-".count))
        return UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    private func establishRootBinding(_ rootFD: Int32, expected: Data) throws {
        let fd = openat(rootFD, "root.binding", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            defer { Darwin.close(fd) }
            try expected.withUnsafeBytes { try Self.writeAll($0, to: fd) }
            guard fsync(fd) == 0, fsync(rootFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
            return
        }
        guard errno == EEXIST,
              try readFileIfPresent(rootFD, name: "root.binding", maximumBytes: 64) == expected else {
            throw ProtectedFilePOSIXError(errno == EEXIST ? EBADMSG : errno)
        }
    }

    private func locateIfPresent(_ reference: ProtectedFileReference, root: ProtectedFileRootContext) throws -> ProtectedFileLocation? {
        if reference.revision >= 2 {
            let name = reference.id.uuidString.lowercased() + ".r" + String(reference.revision)
            guard let fd = try openDirectoryIfPresent(root.objectsFD, name: name) else { return nil }
            do {
                guard try readBinding(fd).reference == reference else { throw ProtectedFilePOSIXError(EBADMSG) }
            } catch {
                _ = Darwin.close(fd)
                throw error
            }
            return ProtectedFileLocation(
                directoryFD: fd, parentFD: root.objectsFD, name: name,
                path: root.objectsPath + "/" + name, ownsParent: false
            )
        }
        guard reference.revision == 1 else { return nil }
        let name = reference.id.uuidString.lowercased() + ".candidate"
        let preferred = root.isObservational
            ? nil
            : (stageSessionByID[reference.id]?.uuidString.lowercased() ?? root.currentSession)
        let discovered = try directoryNames(root.stagingFD)
            .filter { $0 != "." && $0 != ".." && UUID(uuidString: $0) != nil }
            .sorted()
        var sessions = preferred.map { [$0] } ?? []
        sessions.append(contentsOf: discovered.filter { !sessions.contains($0) })
        for session in sessions {
            guard let sessionFD = try openDirectoryIfPresent(root.stagingFD, name: session) else { continue }
            let candidateFD: Int32?
            do {
                candidateFD = try openDirectoryIfPresent(sessionFD, name: name)
            } catch {
                _ = Darwin.close(sessionFD)
                throw error
            }
            guard let fd = candidateFD else {
                _ = Darwin.close(sessionFD)
                continue
            }
            do {
                guard try readBinding(fd).reference == reference else { throw ProtectedFilePOSIXError(EBADMSG) }
            } catch {
                _ = Darwin.close(fd)
                _ = Darwin.close(sessionFD)
                throw error
            }
            if !root.isObservational, let uuid = UUID(uuidString: session) { stageSessionByID[reference.id] = uuid }
            return ProtectedFileLocation(
                directoryFD: fd, parentFD: sessionFD, name: name,
                path: root.stagingPath + "/" + session + "/" + name, ownsParent: true
            )
        }
        return nil
    }

    private func locate(_ reference: ProtectedFileReference, root: ProtectedFileRootContext) throws -> ProtectedFileLocation {
        guard let location = try locateIfPresent(reference, root: root) else {
            throw ProtectedFileFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
        }
        return location
    }

    private func withVerifiedMapping(
        _ reference: ProtectedFileReference,
        location: ProtectedFileLocation,
        until deadline: MonotonicDeadline,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        if let code = fault?(.readback) { throw ProtectedFilePOSIXError(code) }
        try validateDeadline(deadline, operation: reference.operation, scope: reference.scope)
        try validateLocationDirectory(location, reference: reference)
        let fd = try openData(location.directoryFD)
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_nlink == 1,
              before.st_uid == geteuid(), (before.st_mode & 0o777) == 0o600,
              before.st_size > 0, UInt64(before.st_size) == reference.byteCount,
              reference.byteCount <= maximumBytes, reference.byteCount <= UInt64(Int.max) else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        try validateDataEntry(fd, directoryFD: location.directoryFD)
        let length = Int(reference.byteCount)
        let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0)
        guard mapped != MAP_FAILED, let mapped else { throw ProtectedFilePOSIXError(errno) }
        defer { _ = munmap(mapped, length) }
        let bytes = UnsafeRawBufferPointer(start: mapped, count: length)
        var hasher = SHA256()
        var offset = 0
        while offset < length {
            try validateDeadline(deadline, operation: reference.operation, scope: reference.scope)
            let size = min(65_536, length - offset)
            hasher.update(data: Data(bytes: bytes.baseAddress!.advanced(by: offset), count: size))
            offset += size
        }
        guard try SHA256Digest(bytes: Data(hasher.finalize())) == reference.digest else { throw ProtectedFilePOSIXError(EBADMSG) }
        try validateDeadline(deadline, operation: reference.operation, scope: reference.scope)
        try body(bytes)
        var after = stat()
        guard fstat(fd, &after) == 0,
              sameFileSnapshot(before, after) else {
            throw ProtectedFilePOSIXError(ESTALE)
        }
        try validateDataEntry(fd, directoryFD: location.directoryFD)
        try validateLocationDirectory(location, reference: reference)
    }

    private func validateLocationDirectory(_ location: ProtectedFileLocation, reference: ProtectedFileReference) throws {
        var opened = stat()
        var named = stat()
        guard fstat(location.directoryFD, &opened) == 0,
              fstatat(location.parentFD, location.name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFDIR,
              opened.st_uid == geteuid(),
              named.st_uid == geteuid() else {
            throw ProtectedFilePOSIXError(ESTALE)
        }
        guard try readBinding(location.directoryFD).reference == reference else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
    }

    private func validateDataEntry(_ fd: Int32, directoryFD: Int32) throws {
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0,
              fstatat(directoryFD, "data", &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
        guard opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_nlink == 1,
              opened.st_uid == geteuid(),
              (opened.st_mode & 0o777) == 0o600 else {
            throw ProtectedFilePOSIXError(ESTALE)
        }
    }

    private func sameFileSnapshot(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_size == rhs.st_size
            && lhs.st_nlink == rhs.st_nlink
            && lhs.st_uid == rhs.st_uid
            && lhs.st_mode == rhs.st_mode
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private func writeBinding(_ binding: ProtectedFileBinding, directoryFD: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(binding)
        guard bytes.count <= 16_384 else { throw ProtectedFilePOSIXError(EFBIG) }
        let temp = ".binding-" + UUID().uuidString.lowercased()
        try writeExclusiveFile(directoryFD, name: temp, data: bytes)
        guard renameat(directoryFD, temp, directoryFD, "binding") == 0 else {
            let code = errno
            _ = unlinkat(directoryFD, temp, 0)
            throw ProtectedFilePOSIXError(code)
        }
        guard fsync(directoryFD) == 0 else { throw ProtectedFilePOSIXError(errno) }
    }

    private func readBinding(_ directoryFD: Int32) throws -> ProtectedFileBinding {
        guard let bytes = try readFileIfPresent(directoryFD, name: "binding", maximumBytes: 16_384) else {
            throw ProtectedFilePOSIXError(ENOENT)
        }
        do {
            let value = try JSONDecoder().decode(ProtectedFileBinding.self, from: bytes)
            guard value.formatVersion == 1, value.reference != nil else { throw ProtectedFilePOSIXError(EPROTONOSUPPORT) }
            return value
        } catch let error as ProtectedFilePOSIXError {
            throw error
        } catch {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
    }

    private func removeRecord(_ location: ProtectedFileLocation) throws {
        for child in ["data", "binding"] {
            guard try entryType(location.directoryFD, name: child) == S_IFREG else { throw ProtectedFilePOSIXError(ELOOP) }
            guard unlinkat(location.directoryFD, child, 0) == 0 else { throw ProtectedFilePOSIXError(errno) }
        }
        guard unlinkat(location.parentFD, location.name, AT_REMOVEDIR) == 0 else { throw ProtectedFilePOSIXError(errno) }
    }

    private func removeTemporary(sessionFD: Int32, tempName: String) {
        guard let directoryFD = try? openDirectoryIfPresent(sessionFD, name: tempName) else { return }
        defer { Darwin.close(directoryFD) }
        guard let names = try? directoryNames(directoryFD) else { return }
        for child in names where child != "." && child != ".." {
            if (try? entryType(directoryFD, name: child)) == S_IFREG { _ = unlinkat(directoryFD, child, 0) }
        }
        _ = unlinkat(sessionFD, tempName, AT_REMOVEDIR)
        _ = fsync(sessionFD)
    }

    private func backupPolicy(for source: ProtectedFileSource, root: ProtectedFileRootContext) throws -> Bool {
        switch source {
        case .artifact, .transfer, .identityExport, .providerRegistryImport, .providerRegistryExport,
             .anisetteHeaderExport, .databaseImageExport:
            return true
        case .backup:
            return false
        case .existing(let file):
            guard let location = try locateIfPresent(file, root: root) else {
                throw ProtectedFileFailure.make(.staleGeneration, operation: file.operation, scope: file.scope)
            }
            defer { location.close() }
            return (try? URL(fileURLWithPath: location.path, isDirectory: true)
                .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        }
    }

    private func applyPromotedBackupPolicy(
        _ binding: ProtectedFileBinding,
        location: ProtectedFileLocation
    ) throws {
        try applyDirectoryPolicy(
            path: location.path,
            descriptor: location.directoryFD,
            excludedFromBackup: binding.excludedFromBackup
        )
        let dataFD = try openData(location.directoryFD)
        defer { Darwin.close(dataFD) }
        try applyProtection(
            .completeUntilFirstUserAuthentication,
            path: location.path + "/data",
            descriptor: dataFD,
            directory: false
        )
        try applyBackupExclusion(binding.excludedFromBackup, path: location.path + "/data")
        guard fsync(dataFD) == 0, fsync(location.directoryFD) == 0 else {
            throw ProtectedFilePOSIXError(errno)
        }
    }

    private func createFile(_ parentFD: Int32, name: String) throws -> Int32 {
        if let code = fault?(.fileOpen) { throw ProtectedFilePOSIXError(code) }
        let fd = openat(parentFD, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProtectedFilePOSIXError(errno) }
        return fd
    }

    private func createOrOpenFile(
        _ parentFD: Int32,
        name: String,
        mode: mode_t
    ) throws -> Int32 {
        // O_CREAT atomically creates or opens the stable lock inode. Concurrent
        // descriptor-relative initialization can briefly report ENOENT while a peer
        // publishes the same name; retry only that transient lookup result.
        var fd: Int32 = -1
        var lastError: Int32 = ENOENT
        for attempt in 0..<8 {
            fd = openat(parentFD, name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode)
            if fd >= 0 { break }
            lastError = errno
            guard lastError == ENOENT else { throw ProtectedFilePOSIXError(lastError) }
            fd = openat(parentFD, name, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 { break }
            lastError = errno
            guard lastError == ENOENT else { throw ProtectedFilePOSIXError(lastError) }
            var delay = timespec(tv_sec: 0, tv_nsec: Int(250_000 * (1 << attempt)))
            _ = nanosleep(&delay, nil)
        }
        guard fd >= 0 else { throw ProtectedFilePOSIXError(lastError) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        var named = stat()
        guard fstatat(parentFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(code)
        }
        guard named.st_dev == info.st_dev,
              named.st_ino == info.st_ino,
              (named.st_mode & S_IFMT) == S_IFREG,
              named.st_nlink == 1 else {
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(ESTALE)
        }
        guard info.st_uid == geteuid() else {
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(EACCES)
        }
        guard fchmod(fd, mode) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(code)
        }
        return fd
    }

    private func openData(_ directoryFD: Int32) throws -> Int32 {
        if let code = fault?(.fileOpen) { throw ProtectedFilePOSIXError(code) }
        let fd = openat(directoryFD, "data", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ProtectedFilePOSIXError(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        return fd
    }

    private func ensureDirectory(_ parentFD: Int32, name: String) throws -> Int32 {
        if let code = fault?(.directoryCreation) { throw ProtectedFilePOSIXError(code) }
        if mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST { throw ProtectedFilePOSIXError(errno) }
        let fd = try openDirectory(parentFD, name: name)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), fchmod(fd, 0o700) == 0 else {
            let code = errno == 0 ? EACCES : errno
            Darwin.close(fd)
            throw ProtectedFilePOSIXError(code)
        }
        return fd
    }

    private func openDirectory(_ parentFD: Int32, name: String) throws -> Int32 {
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ProtectedFilePOSIXError(errno) }
        return fd
    }

    private func openDirectoryIfPresent(_ parentFD: Int32, name: String) throws -> Int32? {
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { if errno == ENOENT { return nil }; throw ProtectedFilePOSIXError(errno) }
        return fd
    }

    private func secureCreateDirectoryTree(_ path: String) throws -> Int32 {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw ProtectedFilePOSIXError(EINVAL) }
        let components = path.split(separator: "/").map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw ProtectedFilePOSIXError(EINVAL) }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard current >= 0 else { throw ProtectedFilePOSIXError(errno) }
        for component in components {
            var created = false
            var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            if next < 0, errno == ENOENT {
                if let code = fault?(.directoryCreation) {
                    Darwin.close(current)
                    throw ProtectedFilePOSIXError(code)
                }
                if mkdirat(current, component, 0o700) == 0 {
                    created = true
                } else if errno != EEXIST {
                    let code = errno
                    Darwin.close(current)
                    throw ProtectedFilePOSIXError(code)
                }
                next = openat(current, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            guard next >= 0 else {
                let code = errno
                Darwin.close(current)
                throw ProtectedFilePOSIXError(code)
            }
            var info = stat()
            guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                let code = errno == 0 ? ENOTDIR : errno
                Darwin.close(next)
                Darwin.close(current)
                throw ProtectedFilePOSIXError(code)
            }
            if created, (info.st_uid != geteuid() || fchmod(next, 0o700) != 0) {
                let code = errno == 0 ? EACCES : errno
                Darwin.close(next)
                Darwin.close(current)
                throw ProtectedFilePOSIXError(code)
            }
            Darwin.close(current)
            current = next
        }
        return current
    }

    private func applyDirectoryPolicy(path: String, descriptor: Int32, excludedFromBackup: Bool) throws {
        try applyProtection(.completeUntilFirstUserAuthentication, path: path, descriptor: descriptor, directory: true)
        try applyBackupExclusion(excludedFromBackup, path: path)
    }

    private func applyProtection(_ protection: URLFileProtection, path: String, descriptor: Int32, directory: Bool) throws {
        if let code = fault?(.protection) { throw ProtectedFilePOSIXError(code) }
        let expectedMode: mode_t = directory ? 0o700 : 0o600
        guard fchmod(descriptor, expectedMode) == 0 else { throw ProtectedFilePOSIXError(errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ProtectedFilePOSIXError(errno) }
        guard (directory || info.st_nlink == 1), (info.st_mode & 0o777) == expectedMode else {
            throw ProtectedFilePOSIXError(EBADMSG)
        }
        if let code = fault?(.protectionVerification) { throw ProtectedFilePOSIXError(code) }
        #if os(iOS)
        do {
            let writer = NSURL(fileURLWithPath: path, isDirectory: directory)
            try writer.setResourceValue(protection, forKey: .fileProtectionKey)
            // Read the applied class through a fresh URL so verification cannot use
            // a value cached by the setter. Foundation exposes this field as a string.
            let reader = NSURL(fileURLWithPath: path, isDirectory: directory)
            var applied: AnyObject?
            try reader.getResourceValue(&applied, forKey: .fileProtectionKey)
            guard (applied as? URLFileProtection) == protection || (applied as? String) == protection.rawValue else {
                throw ProtectedFilePOSIXError(EIO)
            }
        } catch let error as ProtectedFilePOSIXError {
            throw error
        } catch {
            throw ProtectedFilePOSIXError(EACCES)
        }
        #endif
        protectionEpoch &+= 1
    }

    private func applyBackupExclusion(_ excluded: Bool, path: String) throws {
        if let code = fault?(.backupExclusion) { throw ProtectedFilePOSIXError(code) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        var url = URL(fileURLWithPath: path)
        do {
            try url.setResourceValues(values)
            if let code = fault?(.backupExclusionVerification) { throw ProtectedFilePOSIXError(code) }
            guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == excluded else {
                throw ProtectedFilePOSIXError(EIO)
            }
            protectionEpoch &+= 1
        } catch let error as ProtectedFilePOSIXError {
            throw error
        } catch {
            throw ProtectedFilePOSIXError(EIO)
        }
    }

    private func writeExclusiveFile(_ parentFD: Int32, name: String, data: Data) throws {
        // The same injected write failure used by streamed payload writes also covers durable
        // intent and terminal marker creation, before an empty marker can be left behind.
        if let code = fault?(.write) { throw ProtectedFilePOSIXError(code) }
        let fd = openat(parentFD, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProtectedFilePOSIXError(errno) }
        defer { Darwin.close(fd) }
        try data.withUnsafeBytes { try Self.writeAll($0, to: fd) }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw ProtectedFilePOSIXError(errno) }
    }

    private func readFileIfPresent(_ parentFD: Int32, name: String, maximumBytes: Int) throws -> Data? {
        let fd = openat(parentFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { if errno == ENOENT { return nil }; throw ProtectedFilePOSIXError(errno) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= maximumBytes else { throw ProtectedFilePOSIXError(EBADMSG) }
        var data = Data(count: Int(info.st_size))
        let count = try data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                let readCount = pread(fd, base.advanced(by: offset), buffer.count - offset, off_t(offset))
                if readCount < 0 { if errno == EINTR { continue }; throw ProtectedFilePOSIXError(errno) }
                if readCount == 0 { break }
                offset += readCount
            }
            return offset
        }
        guard count == data.count else { throw ProtectedFilePOSIXError(EBADMSG) }
        return data
    }

    private func entryType(_ parentFD: Int32, name: String) throws -> mode_t {
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw ProtectedFilePOSIXError(errno) }
        return info.st_mode & S_IFMT
    }

    private func directoryNames(_ fd: Int32) throws -> [String] {
        // dup() shares the same open-file description and directory offset. A later
        // reconciliation scan could therefore see an empty directory after an earlier
        // enumeration. Open the directory itself to get an independent stream position.
        let independent = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard independent >= 0 else { throw ProtectedFilePOSIXError(errno) }
        guard let directory = fdopendir(independent) else {
            let code = errno
            Darwin.close(independent)
            throw ProtectedFilePOSIXError(code)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw ProtectedFilePOSIXError(errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            names.append(name)
            guard names.count <= 8_192 else { throw ProtectedFilePOSIXError(EFBIG) }
        }
        return names
    }

    private func lock(_ fd: Int32, mode: Int32, until deadline: MonotonicDeadline, operation: OperationIdentity, scope: Scope) throws {
        while true {
            guard !Task.isCancelled else { throw ProtectedFileFailure.make(.cancelled, operation: operation, scope: scope, domain: .cancellation, certainty: .cancelled) }
            guard !deadline.isExpired(at: clock.now()) else { throw ProtectedFileFailure.make(.deadlineExceeded, operation: operation, scope: scope) }
            if flock(fd, mode | LOCK_NB) == 0 { return }
            let code = errno
            guard code == EWOULDBLOCK || code == EAGAIN || code == EINTR else { throw ProtectedFilePOSIXError(code) }
            usleep(1_000)
        }
    }

    private func validateAgain(_ command: ProtectedFileCommand, authorization: FileScope) throws {
        guard !Task.isCancelled else { throw ProtectedFileFailure.make(.cancelled, operation: command.operation, scope: command.scope, domain: .cancellation, certainty: .cancelled) }
        try command.validate(authorization: authorization, at: clock.now())
    }

    private func validateDeadline(_ deadline: MonotonicDeadline, operation: OperationIdentity, scope: Scope) throws {
        guard !Task.isCancelled else {
            throw ProtectedFileFailure.make(.cancelled, operation: operation, scope: scope, domain: .cancellation, certainty: .cancelled)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw ProtectedFileFailure.make(.deadlineExceeded, operation: operation, scope: scope)
        }
    }

    private func makeReceipt(_ command: ProtectedFileCommand, authorization: FileScope, _ outcome: FileReceipt.Outcome) throws -> FileReceipt {
        do { return try FileReceipt(command: command, authorization: authorization, outcome: outcome, at: clock.now()) }
        catch let failure as Failure where failure.code == .deadlineExceeded {
            throw unknownFailure(command.operation, command.scope)
        }
    }

    private func normalize(_ error: ProtectedFilePOSIXError, operation: OperationIdentity, scope: Scope) -> Failure {
        let code = error.code
        if [ELOOP, ENOTDIR, EBADMSG, ESTALE, EPROTONOSUPPORT].contains(code) {
            return ProtectedFileFailure.make(.integrityFailure, operation: operation, scope: scope, domain: .security, backendCode: Int(code))
        }
        if [EACCES, EPERM, EROFS].contains(code) {
            return ProtectedFileFailure.make(.unavailable, operation: operation, scope: scope, domain: .security, backendCode: Int(code))
        }
        if [EINVAL, EFBIG].contains(code) {
            return ProtectedFileFailure.make(.invalidInput, operation: operation, scope: scope, backendCode: Int(code))
        }
        if [ENOENT, EEXIST].contains(code) {
            return ProtectedFileFailure.make(.staleGeneration, operation: operation, scope: scope, backendCode: Int(code))
        }
        return ProtectedFileFailure.make(.backendFailure, operation: operation, scope: scope, backendCode: Int(code))
    }

    private func pruneReadLeases(at now: MonotonicInstant) {
        let live = readLeases.filter { !$0.value.deadline.isExpired(at: now) }
        if live.count != readLeases.count { readLeaseEpoch &+= 1 }
        readLeases = live
    }

    private func rememberSpent(_ id: UUID) {
        spentReadLeases.insert(id)
        spentReadLeaseOrder.append(id)
        while spentReadLeaseOrder.count > Self.maximumReadLeases {
            spentReadLeases.remove(spentReadLeaseOrder.removeFirst())
        }
    }

    private func rootBinding(_ authorization: FileScope) throws -> Data {
        try rootBinding(
            rootID: authorization.rootID,
            owner: authorization.owner,
            scope: authorization.scope,
            generations: authorization.generations
        )
    }

    private func makeReference(_ file: ProtectedFileReference, revision: UInt64) throws -> ProtectedFileReference {
        try ProtectedFileReference(id: file.id, rootID: file.rootID, owner: file.owner, operation: file.operation, scope: file.scope, generations: file.generations, digest: file.digest, byteCount: file.byteCount, revision: revision)
    }

    private func tombstoneName(
        _ file: ProtectedFileReference,
        action: String,
        attempt: OperationIdentity? = nil,
        terminal: Bool = false
    ) throws -> String {
        let base = file.id.uuidString.lowercased() + ".r" + String(file.revision) + "." + action
        guard let attempt else { return base }
        let attemptDigest = Self.digest(try RecoveryRecordCodec.canonicalEncode(attempt))
        return base + "." + attemptDigest + "." + (terminal ? "done" : "intent")
    }

    private func tombstoneData(
        _ file: ProtectedFileReference,
        action: String,
        attempt: OperationIdentity? = nil
    ) throws -> Data {
        let base = "bystore-protected-file-v1\n\(action)\n\(file.id.uuidString.lowercased())\n\(file.revision)\n\(file.operation.operationID.rawValue.uuidString.lowercased())\n\(file.operation.attemptID.rawValue.uuidString.lowercased())\n\(file.digest.hex)\n\(file.byteCount)"
        guard let attempt else { return Data(base.utf8) }
        let attemptDigest = Self.digest(try RecoveryRecordCodec.canonicalEncode(attempt))
        return Data((base + "\n" + attemptDigest).utf8)
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private func unknownFailure(_ operation: OperationIdentity, _ scope: Scope, _ backendCode: Int32? = nil) -> Failure {
        ProtectedFileFailure.make(.unknownOutcome, operation: operation, scope: scope, certainty: .unknown, retry: .afterReconciliation, recovery: .reconcileEffect, backendCode: backendCode.map(Int.init))
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to fd: Int32) throws {
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if count < 0 { if errno == EINTR { continue }; throw ProtectedFilePOSIXError(errno) }
            guard count > 0 else { throw ProtectedFilePOSIXError(EIO) }
            offset += count
        }
    }
}

enum ProtectedFileFaultPoint: Sendable {
    case directoryCreation
    case fileOpen
    case write
    case partialWrite
    case fileSync
    case directorySync
    case rename
    case afterRename
    case remove
    case unlink
    case descriptorClose
    case readback
    case identityHandoffReadback
    case cleanup
    case protection
    case backupExclusion
    case protectionVerification
    case backupExclusionVerification
    case recoveryLockAttempt
    case recoveryLockAcquired
    case recoverySessionLockAcquired
    case recoverySessionRemoval
    case inventoryRootOpened
    case inventoryStat
    case inventoryAfterDirectoryOpen
    case inventoryEnumeration
}

private enum ProtectedFileFailure {
    static func make(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil,
        domain: FailureDomain = .persistence,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        backendCode: Int? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : domain,
                code: code,
                phase: code == .unknownOutcome ? .observing : .committing,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope,
            backendCode: backendCode
        )
    }
}

private struct ProtectedFilePOSIXError: Error {
    let code: Int32
    init(_ code: Int32) { self.code = code }
}

private struct ProtectedFileBinding: Codable {
    let formatVersion: UInt32
    let record: ProtectedFileReferenceRecord
    let excludedFromBackup: Bool
    init(reference: ProtectedFileReference, excludedFromBackup: Bool) {
        formatVersion = 1
        record = ProtectedFileReferenceRecord(reference)
        self.excludedFromBackup = excludedFromBackup
    }
    var reference: ProtectedFileReference? { record.reference }
}

private struct ProtectedFileReferenceRecord: Codable {
    let id: UUID
    let rootID: UUID
    let owner: ProtectedValueOwner
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let digest: ByStoreDomain.SHA256Digest
    let byteCount: UInt64
    let revision: UInt64
    init(_ value: ProtectedFileReference) {
        id = value.id; rootID = value.rootID; owner = value.owner; operation = value.operation
        scope = value.scope; generations = value.generations; digest = value.digest
        byteCount = value.byteCount; revision = value.revision
    }
    var reference: ProtectedFileReference? {
        try? ProtectedFileReference(id: id, rootID: rootID, owner: owner, operation: operation, scope: scope, generations: generations, digest: digest, byteCount: byteCount, revision: revision)
    }
}

private final class ProtectedFileRootContext {
    let key: String
    let path: String
    let rootFD: Int32
    let stagingFD: Int32
    let objectsFD: Int32
    let sessionsFD: Int32
    let tombstonesFD: Int32
    let operationLockFD: Int32
    let sessionLockFD: Int32
    let currentSessionFD: Int32
    let stagingPath: String
    let objectsPath: String
    let sessionsPath: String
    let tombstonesPath: String
    let currentSession: String
    let bindingRootID: UUID
    let bindingOwner: ProtectedValueOwner
    let bindingScope: Scope
    let bindingGenerations: ContextGenerations
    let isObservational: Bool
    private var observationLockHeld: Bool
    var stagedReferences: [UUID: ProtectedFileReference] = [:]

    init(key: String, path: String, rootFD: Int32, stagingFD: Int32, objectsFD: Int32, sessionsFD: Int32, tombstonesFD: Int32, operationLockFD: Int32, sessionLockFD: Int32, currentSessionFD: Int32, stagingPath: String, objectsPath: String, sessionsPath: String, tombstonesPath: String, currentSession: String, bindingRootID: UUID, bindingOwner: ProtectedValueOwner, bindingScope: Scope, bindingGenerations: ContextGenerations, isObservational: Bool = false, observationLockHeld: Bool = false) {
        self.key = key; self.path = path; self.rootFD = rootFD; self.stagingFD = stagingFD; self.objectsFD = objectsFD
        self.sessionsFD = sessionsFD; self.tombstonesFD = tombstonesFD; self.operationLockFD = operationLockFD
        self.sessionLockFD = sessionLockFD; self.currentSessionFD = currentSessionFD; self.stagingPath = stagingPath
        self.objectsPath = objectsPath; self.sessionsPath = sessionsPath; self.tombstonesPath = tombstonesPath
        self.currentSession = currentSession; self.bindingRootID = bindingRootID; self.bindingOwner = bindingOwner
        self.bindingScope = bindingScope; self.bindingGenerations = bindingGenerations
        self.isObservational = isObservational; self.observationLockHeld = observationLockHeld
    }

    func releaseObservationLock() {
        guard observationLockHeld else { return }
        _ = flock(operationLockFD, LOCK_UN)
        observationLockHeld = false
    }

    deinit {
        releaseObservationLock()
        [rootFD, stagingFD, objectsFD, sessionsFD, tombstonesFD, operationLockFD, sessionLockFD, currentSessionFD]
            .filter { $0 >= 0 }
            .forEach { _ = Darwin.close($0) }
    }
}

private final class ProtectedFileLocation {
    let directoryFD: Int32
    let parentFD: Int32
    let name: String
    let path: String
    private let ownsParent: Bool
    init(directoryFD: Int32, parentFD: Int32, name: String, path: String, ownsParent: Bool) {
        self.directoryFD = directoryFD; self.parentFD = parentFD; self.name = name; self.path = path; self.ownsParent = ownsParent
    }
    func close() {
        Darwin.close(directoryFD)
        if ownsParent { Darwin.close(parentFD) }
    }
}

public struct ProtectedFileSystemClock: MonotonicClock {
    public init() {}
    public func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}
