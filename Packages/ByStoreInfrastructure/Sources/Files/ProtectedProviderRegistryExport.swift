@_spi(ProviderRegistryTransfer) import ByStoreDomain
import CryptoKit
import Foundation

/// M04 composition supplies the registered protected recipient and channel key. Ordinary
/// picker URLs and share destinations cannot be substituted for that recipient.
@_spi(ProviderRegistryTransfer) public actor ProtectedProviderRegistryExport:
    ProtectedProviderRegistryTransfer, ProtectedAnisetteHeaderTransfer
{
    private enum Subject {
        case registry(ConfigSnapshotID)
        case headers(AnisetteHeaderRequest)

        var header: Data {
            switch self {
            case .registry: Data("BYSTR-REGISTRY-1".utf8)
            case .headers: Data("BYSTR-ANIS-HEADERS-1".utf8)
            }
        }

        var purpose: ProtectedValuePurpose {
            switch self {
            case .registry: .providerRegistryExport
            case .headers: .anisetteHeaderExport
            }
        }

        var format: ExportProtection.Format {
            switch self {
            case .registry: .providerRegistry
            case .headers: .anisetteHeaderConfiguration
            }
        }

        var source: ProtectedFileSource {
            switch self {
            case .registry: .providerRegistryExport
            case .headers: .anisetteHeaderExport
            }
        }
    }

    private struct Staged {
        let subject: Subject
        let payloadDigest: ByStoreDomain.SHA256Digest
        let lease: ExportLease
        let file: ProtectedFileReference
        let authorization: FileScope
        let operationDeadline: OperationDeadline
    }

    private let configuration: any ConfigurationPort
    private let headerOwner: (any AnisetteHeaderBaseReader)?
    private let files: ProtectedFileStore
    private let scope: SettingScope
    private let recipientID: UUID
    private let rootID: UUID
    private let destination: ExportProtection.Destination
    private let key: SymmetricKey
    private let clock: any MonotonicClock
    private let deliver: @Sendable (Data, ExportLease) throws -> Void
    private var staged: Staged?
    private var spentOperations: [OperationIdentity: MonotonicDeadline] = [:]
    private var busy = false

    public init(
        configuration: any ConfigurationPort, files: ProtectedFileStore, installationID: InstallationID,
        rootID: UUID, recipientID: UUID, destination: ExportProtection.Destination, key: SymmetricKey,
        clock: any MonotonicClock = ProtectedFileSystemClock(),
        deliver: @escaping @Sendable (Data, ExportLease) throws -> Void
    ) throws {
        try self.init(configuration: configuration, files: files, scope: SettingScope(installationID: installationID),
                      headerOwner: nil, rootID: rootID, recipientID: recipientID,
                      destination: destination, key: key, clock: clock, deliver: deliver)
    }

    public init(
        configuration: any ConfigurationPort, files: ProtectedFileStore, scope: SettingScope,
        headerOwner: (any AnisetteHeaderBaseReader)?, rootID: UUID, recipientID: UUID,
        destination: ExportProtection.Destination, key: SymmetricKey,
        clock: any MonotonicClock = ProtectedFileSystemClock(),
        deliver: @escaping @Sendable (Data, ExportLease) throws -> Void
    ) throws {
        let validScope = headerOwner == nil ? scope.kind == .global : scope.kind == .accountProvider
        guard validScope, destination != .helperTransfer, key.bitCount == 256,
              recipientID.uuidString != "00000000-0000-0000-0000-000000000000" else {
            throw Self.failure(.invalidInput, scope: scope.identity)
        }
        self.configuration = configuration
        self.headerOwner = headerOwner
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
        guard scope.kind == .global, context.configurationRevision == snapshotID.revision,
              context.generations == ContextGenerations() else {
            throw Self.failure(.userRejected, scope: scope.identity)
        }
        return try await prepare(.registry(snapshotID), context: context, operation: operation,
                                 protection: protection, deadline: deadline, expectedPayload: payload.bytes)
    }

    public func prepareHeaderExport(
        _ request: AnisetteHeaderRequest, operation: OperationIdentity, protection: ExportProtection
    ) async throws -> ExportLease {
        guard request.scope == scope, headerOwner != nil else {
            throw Self.failure(.userRejected, scope: scope.identity)
        }
        return try await prepare(.headers(request), context: request.context, operation: operation,
                                 protection: protection, deadline: request.deadline)
    }

    private func prepare(
        _ subject: Subject, context: FrozenContext, operation: OperationIdentity,
        protection: ExportProtection, deadline: MonotonicDeadline, expectedPayload: Data? = nil
    ) async throws -> ExportLease {
        try check(deadline, operationDeadline: context.deadline)
        let now = clock.now()
        spentOperations = spentOperations.filter { !$0.value.isExpired(at: now) }
        guard !busy, spentOperations[operation] == nil, spentOperations.count < 128,
              context.scope == scope.identity, context.operationID == operation.operationID,
              protection.recipientID == recipientID, protection.destination == destination,
              protection.owner == .anisette, protection.purpose == subject.purpose,
              protection.format == subject.format, protection.mode == .encrypted,
              protection.passphrase == nil, !protection.requiresPassphrase else {
            throw Self.failure(.userRejected, scope: scope.identity)
        }
        try protection.validate(operation: operation, scope: scope.identity, generations: context.generations, at: now)
        busy = true
        defer { busy = false }
        if let staged {
            guard staged.lease.deadline.isExpired(at: clock.now()) || staged.operationDeadline.isExpired(at: Date()) else {
                throw Self.failure(.unavailable, scope: scope.identity)
            }
            try await cleanup(staged)
            self.staged = nil
        }
        let payload = try await validatedPayload(subject)
        if let expectedPayload, payload != expectedPayload {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        try check(deadline, operationDeadline: context.deadline)
        let output = UUID()
        let lease = try ExportLease(id: UUID(), stagedOutputID: output, rootID: rootID,
            handoffID: UUID(), owner: .anisette, protection: protection, operation: operation,
            scope: scope.identity, generations: context.generations, deadline: deadline, issuedAt: clock.now())
        let box = try AES.GCM.seal(payload, using: key, authenticating: subject.header)
        guard let combined = box.combined else { throw Self.failure(.integrityFailure, scope: scope.identity) }
        let encrypted = subject.header + combined
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: encrypted)))
        let stage = try ProtectedFileStage(id: output, source: subject.source, operation: operation,
            scope: scope.identity, generations: context.generations, digest: digest,
            byteCount: UInt64(encrypted.count), deadline: deadline)
        let authorization = try FileScope(rootID: rootID, owner: .anisette, operation: operation, scope: scope.identity,
            generations: context.generations, allowedActions: [.write, .read, .delete], deadline: deadline)
        let receipt: FileReceipt
        do {
            switch subject {
            case .registry:
                receipt = try await files.stageRegistryFile(stage, bytes: encrypted, authorization: authorization)
            case .headers:
                receipt = try await files.stageAnisetteHeaderFile(stage, bytes: encrypted, authorization: authorization)
            }
        } catch let failure as Failure where failure.effectCertainty == .unknown || failure.effectCertainty == .partial {
            spentOperations[operation] = deadline
            throw failure
        }
        switch receipt.outcome {
        case .staged(let file):
            staged = Staged(subject: subject, payloadDigest: try SHA256Digest(bytes: Data(SHA256.hash(data: payload))),
                            lease: lease, file: file, authorization: authorization, operationDeadline: context.deadline)
            // A confirmed stage remains available for cleanup. Handoff checks cancellation
            // separately before any bytes can leave the owner.
            return lease
        case .partial(let failure), .unknown(let failure):
            spentOperations[operation] = deadline
            throw failure
        default: throw Self.failure(.integrityFailure, scope: scope.identity)
        }
    }

    /// Rechecks the subject before handing off through the M17 lease. The lease verifies
    /// its staged ciphertext and remains borrowed through the recipient callback.
    public func handoff(_ lease: ExportLease) async throws -> Failure? {
        guard !busy, let current = staged, current.lease == lease, spentOperations[lease.operation] == nil else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }
        try check(lease.deadline, operationDeadline: current.operationDeadline)
        busy = true
        defer { busy = false }

        let payload = try await validatedPayload(current.subject)
        try check(lease.deadline, operationDeadline: current.operationDeadline)
        guard try SHA256Digest(bytes: Data(SHA256.hash(data: payload))) == current.payloadDigest else {
            throw Self.failure(.staleGeneration, scope: scope.identity)
        }

        spentOperations[lease.operation] = lease.deadline
        let deliver = self.deliver
        try await files.handoffAnisetteExport(lease, authorization: current.authorization) { bytes in
            guard !current.operationDeadline.isExpired(at: Date()) else {
                throw Self.failure(.deadlineExceeded, scope: lease.scope, operation: lease.operation)
            }
            do {
                try deliver(Data(bytes), lease)
            } catch {
                throw Self.failure(.unknownOutcome, scope: lease.scope, operation: lease.operation)
            }
        }
        staged = nil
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

    private func validatedPayload(_ subject: Subject) async throws -> Data {
        switch subject {
        case .registry(let expectedID):
            let current = try await configuration.snapshot(scope)
            guard current.id == expectedID, let saved = current.providerRegistry else {
                throw Self.failure(.staleGeneration, scope: scope.identity)
            }
            return try ProviderSettings.protectedRegistryExport(saved).bytes
        case .headers(let request):
            guard let headerOwner else { throw Self.failure(.unavailable, scope: scope.identity) }
            return try await AnisetteHeaderSettings.portableJSON(for: request, configuration: configuration,
                owner: headerOwner, clock: clock, wallClock: { Date() })
        }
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

    private func check(_ deadline: MonotonicDeadline, operationDeadline: OperationDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope.identity) }
        if deadline.isExpired(at: clock.now()) || operationDeadline.isExpired(at: Date()) {
            throw Self.failure(.deadlineExceeded, scope: scope.identity)
        }
    }

    private static func failure(_ code: FailureCode, scope: Scope, operation: OperationIdentity? = nil) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .configuration,
            code: code, phase: .transferring, retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
    }
}
