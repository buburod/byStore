@_spi(ProviderRegistryTransfer) import ByStoreDomain
import CryptoKit
import Foundation

/// M04 composition supplies an already registered protected recipient and its symmetric
/// channel key. No picker URL or ordinary share destination can construct that admission.
@_spi(ProviderRegistryTransfer) public actor ProtectedProviderRegistryExport: ProtectedProviderRegistryTransfer {
    private struct Staged {
        let snapshotID: ConfigSnapshotID
        let lease: ExportLease
        let file: ProtectedFileReference
        let authorization: FileScope
        let operationDeadline: OperationDeadline
    }

    private static let header = Data("BYSTR-REGISTRY-1".utf8)
    private let configuration: any ConfigurationPort
    private let files: ProtectedFileStore
    private let scope: SettingScope
    private let recipientID: UUID
    private let rootID: UUID
    private let destination: ExportProtection.Destination
    private let key: SymmetricKey
    private let clock: any MonotonicClock
    private let deliver: @Sendable (Data, ExportLease) throws -> Void
    private var staged: Staged?
    private var entered: [OperationIdentity: MonotonicDeadline] = [:]
    private var busy = false

    public init(
        configuration: any ConfigurationPort, files: ProtectedFileStore, installationID: InstallationID,
        rootID: UUID, recipientID: UUID, destination: ExportProtection.Destination, key: SymmetricKey,
        clock: any MonotonicClock = ProtectedFileSystemClock(),
        deliver: @escaping @Sendable (Data, ExportLease) throws -> Void
    ) throws {
        let scope = try SettingScope(installationID: installationID)
        guard destination != .helperTransfer, key.bitCount == 256,
              recipientID.uuidString != "00000000-0000-0000-0000-000000000000" else {
            throw Self.failure(.invalidInput, scope: scope.identity)
        }
        self.configuration = configuration
        self.files = files
        self.scope = scope
        self.rootID = rootID
        self.recipientID = recipientID
        self.destination = destination
        self.key = key
        self.clock = clock
        self.deliver = deliver
    }

    public func prepareRegistryExport(
        _ payload: ProtectedProviderRegistryJSON, snapshotID: ConfigSnapshotID,
        context: FrozenContext, operation: OperationIdentity, protection: ExportProtection, deadline: MonotonicDeadline
    ) async throws -> ExportLease {
        try check(deadline)
        let now = clock.now()
        entered = entered.filter { !$0.value.isExpired(at: now) }
        guard !busy, entered[operation] == nil, entered.count < 128,
              context.scope == scope.identity, context.configurationRevision == snapshotID.revision,
              context.operationID == operation.operationID, context.generations == ContextGenerations(),
              !context.isExpired(at: Date()), protection.recipientID == recipientID, protection.destination == destination,
              protection.owner == .anisette, protection.purpose == .providerRegistryExport,
              protection.format == .providerRegistry, protection.mode == .encrypted,
              protection.passphrase == nil, !protection.requiresPassphrase else {
            throw Self.failure(.userRejected, scope: scope.identity)
        }
        try protection.validate(operation: operation, scope: scope.identity, generations: context.generations, at: clock.now())
        busy = true
        defer { busy = false }
        if let staged {
            guard staged.lease.deadline.isExpired(at: clock.now()) || staged.operationDeadline.isExpired(at: Date()) else {
                throw Self.failure(.unavailable, scope: scope.identity)
            }
            try await cleanup(staged)
            self.staged = nil
        }
        let current = try await configuration.snapshot(scope)
        try check(deadline)
        guard current.id == snapshotID, let saved = current.providerRegistry,
              try ProviderSettings.protectedRegistryExport(saved) == payload else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        let output = UUID()
        let lease = try ExportLease(id: UUID(), stagedOutputID: output, rootID: rootID,
            handoffID: UUID(), owner: .anisette, protection: protection, operation: operation,
            scope: scope.identity, generations: context.generations, deadline: deadline, issuedAt: clock.now())
        let box = try AES.GCM.seal(payload.bytes, using: key, authenticating: Self.header)
        guard let combined = box.combined else { throw Self.failure(.integrityFailure, scope: scope.identity) }
        let encrypted = Self.header + combined
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: encrypted)))
        let stage = try ProtectedFileStage(id: output, source: .providerRegistryExport, operation: operation,
            scope: scope.identity, generations: context.generations, digest: digest,
            byteCount: UInt64(encrypted.count), deadline: deadline)
        let authorization = try FileScope(rootID: rootID, owner: .anisette, operation: operation, scope: scope.identity,
            generations: context.generations, allowedActions: [.write, .read, .delete], deadline: deadline)
        switch try await files.stageRegistryFile(stage, bytes: encrypted, authorization: authorization).outcome {
        case .staged(let file):
            staged = Staged(snapshotID: snapshotID, lease: lease, file: file, authorization: authorization,
                            operationDeadline: context.deadline)
            return lease
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw Self.failure(.integrityFailure, scope: scope.identity)
        }
    }

    /// The shared M17 lease registry admits one borrow and verifies the exact staged ciphertext.
    /// The protected destination callback is entered once. Failure after entry stays uncertain.
    /// A returned failure describes cleanup after a confirmed delivery. A thrown failure
    /// preserves the delivery result's uncertainty and never authorizes redispatch.
    public func handoff(_ lease: ExportLease) async throws -> Failure? {
        try check(lease.deadline)
        guard !busy, let current = staged, current.lease == lease, entered[lease.operation] == nil else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        busy = true
        defer { busy = false }
        guard try await configuration.snapshot(scope).id == current.snapshotID else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        try check(lease.deadline)
        guard !current.operationDeadline.isExpired(at: Date()) else {
            throw Self.failure(.deadlineExceeded, scope: scope.identity)
        }
        entered[lease.operation] = lease.deadline
        self.staged = nil
        let deliver = self.deliver
        try await files.handoffRegistryExport(lease, authorization: current.authorization) { bytes in
            do {
                try deliver(Data(bytes), lease)
            } catch {
                throw Self.failure(.unknownOutcome, scope: lease.scope)
            }
        }
        do {
            try await cleanup(current)
            return nil
        } catch let failure as Failure {
            return failure
        } catch {
            return Self.failure(.persistenceFailure, scope: scope.identity)
        }
    }

    public func cancel(_ lease: ExportLease) async throws {
        guard !busy, let current = staged, current.lease == lease else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        busy = true
        defer { busy = false }
        try await cleanup(current)
        staged = nil
    }

    private func cleanup(_ staged: Staged) async throws {
        let deadline = try MonotonicDeadline.after(nanoseconds: 5_000_000_000, using: clock)
        let authority = try FileScope(rootID: staged.file.rootID, owner: .anisette, operation: staged.file.operation,
            scope: staged.file.scope, generations: staged.file.generations, allowedActions: [.delete], deadline: deadline)
        let command = ProtectedFileCommand.cleanupStage(staged.file, expectedRevision: staged.file.revision)
        switch try await files.files(command, authorization: authority).outcome {
        case .cleaned: return
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw Self.failure(.integrityFailure, scope: scope.identity)
        }
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope.identity) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, scope: scope.identity) }
    }

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .configuration,
            code: code, phase: .transferring, retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none), scope: scope)
    }
}
