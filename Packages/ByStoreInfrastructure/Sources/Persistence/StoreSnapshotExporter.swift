@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Darwin
import Foundation
import SQLite3

/// M17 admits the database image and uses the existing protected file and lease adapters.
/// The recipient and its channel key come from owner composition.
@_spi(PrivateStore)
public actor DatabaseMaintenanceRepository: DatabaseMaintenancePort {
    private struct Staged: Sendable {
        let request: DatabaseImageExport
        let lease: ExportLease
        let file: ProtectedFileReference
        let capability: FileScope
    }

    private let store: PrivateStore
    private let files: ProtectedFileStore
    private let recipient: StoreSnapshotExporter.Recipient
    private let rootID: UUID
    private let deliver: @Sendable (Data, ExportLease) throws -> Void
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private var staged: Staged?
    private var spent: [OperationIdentity: MonotonicDeadline] = [:]
    private var busy = false

    public init(
        store: PrivateStore, files: ProtectedFileStore, scope: Scope, rootID: UUID, recipientID: UUID,
        destination: ExportProtection.Destination, key: SymmetricKey, clock: any MonotonicClock,
        wallClock: @escaping @Sendable () -> Date = Date.init,
        deliver: @escaping @Sendable (Data, ExportLease) throws -> Void
    ) {
        self.store = store
        self.files = files
        self.rootID = rootID
        self.recipient = .init(id: recipientID, scope: scope, destination: destination, key: key)
        self.clock = clock
        self.wallClock = wallClock
        self.deliver = deliver
    }

    public func reviewRecreation(_ request: DatabaseMaintenanceRequest) async throws -> DatabaseRecreationReview {
        do {
            let review = try await store.withDatabaseMaintenanceAuthority(request, requireRecreationRequest: true,
                wallClock: wallClock) { authority, _, revision in
                guard let revision else { throw Self.failure(.userRejected, request) }
                return try StoreMigrator.reviewRecreation(request, requestRevision: revision, authority: authority)
            }
            try request.validate(wallNow: wallClock(), now: clock.now())
            return review
        } catch let failure as Failure { throw failure }
        catch StoreMigrationError.recoveryRequired { throw Self.failure(.unavailable, request) }
        catch { throw Self.failure(.persistenceFailure, request) }
    }

    public func authorizeRecreation(_ review: DatabaseRecreationReview, answer: DecisionAnswer) async throws {
        let request = review.request
        let clock = self.clock
        let wallClock = self.wallClock
        do {
            try await store.withDatabaseMaintenanceAuthority(request, requireRecreationRequest: true,
                wallClock: wallClock) { authority, _, revision in
                guard let revision else { throw Self.failure(.userRejected, request) }
                let context = DecisionValidationContext(operationID: request.operation.operationID,
                    attemptID: request.operation.attemptID, generations: request.context.generations)
                guard (try? review.decision.validate(answer, in: context, at: clock.now())) == .approve else {
                    if review.decision.deadline.isExpired(at: clock.now()) {
                        throw Self.failure(.deadlineExceeded, request)
                    }
                    throw Self.failure(.userRejected, request)
                }
                try StoreMigrator.authorizeRecreation(review, requestRevision: revision, authority: authority) {
                    try request.validate(wallNow: wallClock(), now: clock.now())
                }
            }
        } catch let failure as Failure { throw failure }
        catch StoreMigrationError.invalidMigrationEvidence { throw Self.failure(.staleGeneration, request) }
        catch { throw Self.failure(.persistenceFailure, request) }
    }

    public func exportImage(_ request: DatabaseImageExport, handoffID: UUID) async throws -> ExportLease {
        let base = request.request
        let scope = base.context.scope
        let now = clock.now()
        try base.validate(wallNow: wallClock(), now: now)
        spent = spent.filter { !$0.value.isExpired(at: now) }
        guard !busy, spent[base.operation] == nil, spent.count < 128 else {
            throw Self.failure(.unavailable, base)
        }
        guard recipient.scope == scope, recipient.id == request.protection.recipientID,
              recipient.destination == request.protection.destination else {
            throw Self.failure(.userRejected, base)
        }
        busy = true
        defer { busy = false }
        if let staged {
            guard staged.lease.deadline.isExpired(at: now) || staged.request.request.context.isExpired(at: wallClock()) else {
                throw Self.failure(.unavailable, base)
            }
            try await cleanup(staged)
            self.staged = nil
        }
        let output = UUID()
        let lease = try ExportLease(id: UUID(), stagedOutputID: output, rootID: rootID, handoffID: handoffID,
            owner: .diagnostics, protection: request.protection, operation: base.operation, scope: scope,
            generations: base.context.generations, deadline: base.deadline, issuedAt: clock.now())
        let clock = self.clock
        let recipient = self.recipient
        let ciphertext = try await store.withDatabaseMaintenanceAuthority(base, wallClock: wallClock) { authority, _, _ in
            try StoreSnapshotExporter(authority: authority, clock: clock).seal(operation: base.operation, scope: scope,
                protection: request.protection, recipient: recipient, deadline: base.deadline, maximumBytes: request.maximumBytes)
        }
        try base.validate(wallNow: wallClock(), now: clock.now())
        let stage = try ProtectedFileStage(id: output, source: .databaseImageExport, operation: base.operation,
            scope: scope, generations: base.context.generations,
            digest: .init(bytes: Data(SHA256.hash(data: ciphertext))), byteCount: UInt64(ciphertext.count), deadline: base.deadline)
        let capability = try FileScope(rootID: rootID, owner: .diagnostics, operation: base.operation, scope: scope,
            generations: base.context.generations, allowedActions: [.write, .read, .delete], deadline: base.deadline)
        spent[base.operation] = base.deadline
        switch try await files.stageDatabaseImage(stage, ciphertext: ciphertext, authorization: capability).outcome {
        case .staged(let file):
            staged = Staged(request: request, lease: lease, file: file, capability: capability)
            return lease
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw Self.failure(.integrityFailure, base)
        }
    }

    /// Returns cleanup evidence independently of the already confirmed transfer.
    public func handoffImage(_ lease: ExportLease) async throws -> Failure? {
        guard !busy, let current = staged, current.lease == lease else {
            throw Self.leaseFailure(.staleGeneration, lease)
        }
        let base = current.request.request
        busy = true
        defer { busy = false }
        let files = self.files
        let deliver = self.deliver
        let clock = self.clock
        let wallClock = self.wallClock
        try await store.withDatabaseMaintenanceAuthority(base, wallClock: wallClock) { _, admission, _ in
            try lease.validate(owner: .diagnostics, protection: current.request.protection, handoffID: current.lease.handoffID,
                operation: base.operation, scope: base.context.scope, generations: base.context.generations, at: clock.now())
            try await files.handoffDatabaseImage(lease, authorization: current.capability, admission: admission) { bytes in
                try base.validate(wallNow: wallClock(), now: clock.now())
                do {
                    try deliver(Data(bytes), lease)
                } catch {
                    throw Self.leaseFailure(.unknownOutcome, lease)
                }
            }
        }
        do {
            try await cleanup(current)
            staged = nil
            return nil
        } catch let failure as Failure { return failure }
        catch { return Self.leaseFailure(.persistenceFailure, lease) }
    }

    public func cancelImage(_ lease: ExportLease) async throws {
        guard !busy, let current = staged, current.lease == lease else {
            throw Self.leaseFailure(.staleGeneration, lease)
        }
        busy = true
        defer { busy = false }
        try await cleanup(current)
        staged = nil
    }

    private func cleanup(_ staged: Staged) async throws {
        let file = staged.file
        let deadline = try MonotonicDeadline.after(nanoseconds: 5_000_000_000, using: clock)
        let capability = try FileScope(rootID: file.rootID, owner: .diagnostics, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.delete], deadline: deadline)
        switch try await files.files(.cleanupStage(file, expectedRevision: file.revision), authorization: capability).outcome {
        case .cleaned: return
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw Self.leaseFailure(.integrityFailure, staged.lease)
        }
    }

    private static func failure(_ code: FailureCode, _ request: DatabaseMaintenanceRequest) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.context.scope)
    }

    private static func leaseFailure(_ code: FailureCode, _ lease: ExportLease) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: .never, effectCertainty: code == .unknownOutcome ? .unknown : .unavailable,
            recoveryAction: .none), operationID: lease.operation.operationID, attemptID: lease.operation.attemptID, scope: lease.scope)
    }
}

/// M17's protected-store snapshot reader. The SQLite backup API captures one committed
/// revision, including committed pages that still reside in the WAL. SQLite owns the SHM
/// index. An exported image never combines separately copied database and sidecar versions.
struct StoreSnapshotExporter: Sendable {
    private let authority: StoreMigrationAuthority
    private let clock: any MonotonicClock

    init(authority: StoreMigrationAuthority, clock: any MonotonicClock) {
        self.authority = authority
        self.clock = clock
    }

    struct Recipient: Sendable, CustomDebugStringConvertible {
        let id: UUID
        let scope: Scope
        let destination: ExportProtection.Destination
        let key: SymmetricKey

        var debugDescription: String { "StoreSnapshotExporter.Recipient(<redacted>)" }
    }

    /// The original M17 owner supplies the registered protected recipient and the
    /// authoritative installation. No cleartext database crosses this adapter.
    func seal(operation: OperationIdentity, scope: Scope, protection: ExportProtection,
              recipient: Recipient, deadline: MonotonicDeadline,
              maximumBytes: UInt64 = DiagnosticExport.maximumByteCount) throws -> Data {
        guard protection.owner == .diagnostics, protection.purpose == .databaseImageExport,
              protection.format == .databaseImage, protection.mode == .encrypted,
              protection.recipientID == recipient.id, protection.destination == recipient.destination,
              recipient.scope == scope, recipient.key.bitCount == 256,
              protection.passphrase == nil, !protection.requiresPassphrase else {
            throw failure(.userRejected, operation, scope)
        }
        try protection.validate(operation: operation, scope: scope, generations: .init(), at: clock.now())
        let header = Data(("byStore:private-store:v1:" + scope.installationID.rawValue.uuidString
            + ":" + operation.operationID.rawValue.uuidString + ":" + operation.attemptID.rawValue.uuidString
            + ":" + recipient.id.uuidString + ":" + protection.destination.rawValue).utf8)
        return try withSnapshot(operation: operation, scope: scope, deadline: deadline, maximumBytes: maximumBytes) { bytes in
            guard let address = bytes.baseAddress else { throw failure(.integrityFailure, operation, scope) }
            let cleartext = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: address), count: bytes.count, deallocator: .none)
            let sealed = try AES.GCM.seal(cleartext, using: recipient.key, authenticating: header)
            guard let combined = sealed.combined else { throw failure(.integrityFailure, operation, scope) }
            guard UInt64(combined.count) <= maximumBytes else { throw failure(.invalidInput, operation, scope) }
            return combined
        }
    }

    /// No source path, sidecar path, or general database handle is accepted or returned.
    private func withSnapshot<Result>(
        operation: OperationIdentity, scope: Scope, deadline: MonotonicDeadline,
        maximumBytes: UInt64 = DiagnosticExport.maximumByteCount,
        use: (UnsafeRawBufferPointer) throws -> Result
    ) throws -> Result {
        guard scope.accountID == nil, scope.teamID == nil, scope.deviceID == nil,
              scope.appID == nil, scope.sourceID == nil,
              (1...DiagnosticExport.maximumByteCount).contains(maximumBytes) else {
            throw failure(.invalidInput, operation, scope)
        }
        try check(deadline, operation, scope)
        let retained: StoreMigrationAuthority
        do {
            retained = try authority.retainForResourceAdmission()
        } catch {
            throw failure(.unavailable, operation, scope)
        }
        defer { retained.close() }
        let url = retained.rootURL.appendingPathComponent(StoreMigrator.storeFileName, isDirectory: false)
        try validateFamily(at: url, operation: operation, scope: scope)
        do {
            guard let identity = try StoreMigrator.applicationStoreIdentity(authority: retained, model: PrivateStore.makeModel()),
                  identity.installation == scope.installationID else {
                throw failure(.staleGeneration, operation, scope)
            }
        } catch let error as Failure { throw error }
        catch { throw failure(.integrityFailure, operation, scope) }
        try validateFamily(at: url, operation: operation, scope: scope)

        let source = try open(url.path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,
                              operation: operation, scope: scope)
        defer { sqlite3_close_v2(source) }
        let target = try open(":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                              operation: operation, scope: scope)
        defer { sqlite3_close_v2(target) }

        // Reading the page count establishes the source read transaction before the backup.
        // Concurrent commits after this point cannot change the image or evade the byte bound.
        guard sqlite3_exec(source, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw failure(.persistenceFailure, operation, scope)
        }
        defer { sqlite3_exec(source, "ROLLBACK", nil, nil, nil) }
        let allocation: UInt64
        do { allocation = try StoreMigrator.sqliteImageByteCount(on: source) }
        catch { throw failure(.integrityFailure, operation, scope) }
        guard allocation <= maximumBytes else {
            throw failure(.invalidInput, operation, scope)
        }
        try backup(from: source, to: target, deadline: deadline, operation: operation, scope: scope)
        try check(deadline, operation, scope)
        var count: Int64 = 0
        guard let data = sqlite3_serialize(target, "main", &count, 0) else {
            throw failure(.persistenceFailure, operation, scope)
        }
        defer {
            if let length = Int(exactly: count), length > 0 {
                memset_s(data, length, 0, length)
            }
            sqlite3_free(data)
        }
        let signature = Array("SQLite format 3\0".utf8)
        guard count >= 100, UInt64(count) == allocation,
              UnsafeBufferPointer(start: data, count: signature.count).elementsEqual(signature),
              data[18] == data[19], data[18] == 1 || data[18] == 2 else {
            throw failure(.integrityFailure, operation, scope)
        }
        // SQLite's backup copies committed WAL pages into the destination. Normalize only
        // this detached image so it can be reopened without sidecars.
        data[18] = 1
        data[19] = 1
        let result = try use(UnsafeRawBufferPointer(start: data, count: Int(count)))
        try check(deadline, operation, scope)
        return result
    }

    private func backup(from source: OpaquePointer, to target: OpaquePointer, deadline: MonotonicDeadline,
                        operation: OperationIdentity, scope: Scope) throws {
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else {
            throw failure(.persistenceFailure, operation, scope)
        }
        do {
            while true {
                try check(deadline, operation, scope)
                switch sqlite3_backup_step(backup, 32) {
                case SQLITE_DONE: break
                case SQLITE_OK: continue
                case SQLITE_BUSY, SQLITE_LOCKED: throw failure(.unavailable, operation, scope)
                default: throw failure(.persistenceFailure, operation, scope)
                }
                break
            }
        } catch {
            sqlite3_backup_finish(backup)
            throw error
        }
        guard sqlite3_backup_finish(backup) == SQLITE_OK else {
            throw failure(.persistenceFailure, operation, scope)
        }
    }

    private func open(_ name: String, flags: Int32, operation: OperationIdentity, scope: Scope) throws -> OpaquePointer {
        var connection: OpaquePointer?
        let status = sqlite3_open_v2(name, &connection, flags, nil)
        guard status == SQLITE_OK, let connection else {
            if let connection { sqlite3_close_v2(connection) }
            throw failure(.unavailable, operation, scope)
        }
        return connection
    }

    private func validateFamily(at url: URL, operation: OperationIdentity, scope: Scope) throws {
        var present = Set<String>()
        for suffix in ["", "-wal", "-shm"] {
            var metadata = stat()
            guard lstat(url.path + suffix, &metadata) == 0 else {
                if errno == ENOENT, !suffix.isEmpty { continue }
                throw failure(.unavailable, operation, scope)
            }
            guard (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_uid == geteuid(),
                  metadata.st_nlink == 1, (metadata.st_mode & 0o077) == 0 else {
                throw failure(.integrityFailure, operation, scope)
            }
            present.insert(suffix)
        }
        guard present.contains("-wal") == present.contains("-shm") else {
            throw failure(.integrityFailure, operation, scope)
        }
    }

    private func check(_ deadline: MonotonicDeadline, _ operation: OperationIdentity, _ scope: Scope) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, scope) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, operation, scope) }
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled ? .cancellation : .persistence, code: code,
            phase: .observing, retry: cancelled ? .newAttempt : .safeRead,
            effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: cancelled ? .startNewAttempt : .retrySafeRead),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
