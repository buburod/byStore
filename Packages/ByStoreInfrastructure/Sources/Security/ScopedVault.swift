import ByStoreDomain
import CoreFoundation
import CryptoKit
import Dispatch
import Foundation
import Security

/// The input owner lends bytes only for the synchronous callback. Implementations must claim
/// the opaque handle once, validate its complete binding, and clear their mutable source buffer
/// after a successful callback. If the callback throws, the source may retain it for a safe retry.
public protocol VaultSecretInputAccess: Sendable {
    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws
}

/// Transfer input is claimed by its authorized account-transfer owner before the callback and
/// discarded after that one attempt even when the consumer throws (the outcome may be unknown).
/// The vault never parses, decrypts, persists, or returns the input bytes.
public protocol VaultTransferInputAccess: Sendable {
    func withTransferInput(
        _ input: ProtectedTransferInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws
}

/// Bounded M12 handoff for a claimed transfer payload. Implementations may parse or copy the
/// bytes only inside their synchronous owner call and must not retain the borrowed pointer.
public protocol VaultTransferInputConsumer: Sendable {
    func consume(
        _ bytes: UnsafeRawBufferPointer,
        input: ProtectedTransferInput,
        authorization: VaultScope
    ) throws
}

/// Owner-issued namespace facts that are intentionally absent from the shared `SecretRef`.
/// Fingerprints are public-key digests, never private-key material; descriptions redact all values.
public enum VaultNamespaceBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case provider(ProviderStateKey)
    case signingKeyFingerprint(PublicKeyFingerprint)
    case pairing(identity: PairingRecordIdentity, protocolKind: PairingProtocol)
    case accountTransfer(AccountTransferCandidateID)
    case backup(BackupID)

    public var description: String { "VaultNamespaceBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-held issuer and private namespace facts recovered from the one-shot input slot.
public struct VaultInputBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let issuer: ProtectedValueOwner
    public let namespace: VaultNamespaceBinding?

    public init(issuer: ProtectedValueOwner, namespace: VaultNamespaceBinding? = nil) {
        self.issuer = issuer
        self.namespace = namespace
    }

    public var description: String { "VaultInputBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// Supplies the exact owner-side namespace expected when a ref is borrowed or removed.
/// The vault never infers provider, signing-key or pairing identity from a caller-supplied ref.
public protocol VaultReferenceAuthority: Sendable {
    func expectedNamespaceBinding(for authorization: VaultScope, reference: SecretRef) throws -> VaultNamespaceBinding?
}

/// Atomically validates and claims an export lease. File bytes remain owned by the protected-file adapter.
public protocol VaultExportLeaseAccess: Sendable {
    func claim(_ lease: ExportLease, authorization: VaultScope, at now: MonotonicInstant) throws
}

/// Redacted configuration failures from the infrastructure adapter initializer.
public enum ScopedVaultConfigurationError: Error, Equatable, Sendable {
    case missingBundleIdentifier
    case invalidMaximumBorrowDuration
    case invalidServiceIdentifier
}

/// System Security.framework vault adapter for the accepted M17 `VaultCommand` contract.
///
/// Secret bytes are lent only through `withBorrowedSecret` and never appear in Domain values.
/// The callback is synchronous and nonescaping; actor isolation makes removal wait until it drains.
public actor ScopedVault {
    public static let maximumSecretBytes = 1_048_576
    public static let maximumBorrowDurationNanoseconds: UInt64 = 300_000_000_000

    private let keychain: any ScopedVaultKeychainClient
    private let clock: any MonotonicClock
    private let inputAccess: (any VaultSecretInputAccess)?
    private let transferInputAccess: (any VaultTransferInputAccess)?
    private let transferInputConsumer: (any VaultTransferInputConsumer)?
    private let referenceAuthority: (any VaultReferenceAuthority)?
    private let exportLeaseAccess: (any VaultExportLeaseAccess)?
    private let maximumBorrowDuration: UInt64
    private let requiresReservationFence: Bool

    private var leases: [UUID: BorrowLeaseState] = [:]
    private var leaseByReference: [UUID: UUID] = [:]
    private var releasedLeaseOrder: [UUID] = []
    private var releasedLeaseIDs: Set<UUID> = []

    /// Creates an adapter backed by the platform Security framework. The service is private to
    /// this app installation; no access-group attribute is requested, so helpers and widgets do
    /// not gain access through an app-group entitlement.
    public init(
        clock: (any MonotonicClock)? = nil,
        inputAccess: (any VaultSecretInputAccess)? = nil,
        transferInputAccess: (any VaultTransferInputAccess)? = nil,
        transferInputConsumer: (any VaultTransferInputConsumer)? = nil,
        referenceAuthority: (any VaultReferenceAuthority)? = nil,
        exportLeaseAccess: (any VaultExportLeaseAccess)? = nil,
        maximumBorrowDurationNanoseconds: UInt64 = 120_000_000_000
    ) throws {
        guard (1...Self.maximumBorrowDurationNanoseconds).contains(maximumBorrowDurationNanoseconds) else {
            throw ScopedVaultConfigurationError.invalidMaximumBorrowDuration
        }
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            throw ScopedVaultConfigurationError.missingBundleIdentifier
        }
        let service = bundleIdentifier + ".private-vault.v1"
        guard Self.isValidServiceIdentifier(service) else {
            throw ScopedVaultConfigurationError.invalidServiceIdentifier
        }
        let policy = ScopedVaultKeychainPolicy(serviceIdentifier: service)
        self.keychain = SystemScopedVaultKeychain(policy: policy)
        self.clock = clock ?? SystemVaultClock()
        self.inputAccess = inputAccess
        self.transferInputAccess = transferInputAccess
        self.transferInputConsumer = transferInputConsumer
        self.referenceAuthority = referenceAuthority
        self.exportLeaseAccess = exportLeaseAccess
        self.maximumBorrowDuration = maximumBorrowDurationNanoseconds
        self.requiresReservationFence = true
    }

    /// Internal injection point used by deterministic integration tests. It does not expose a
    /// general Keychain abstraction outside the Infrastructure module.
    init(
        keychain: any ScopedVaultKeychainClient,
        clock: any MonotonicClock,
        inputAccess: (any VaultSecretInputAccess)? = nil,
        transferInputAccess: (any VaultTransferInputAccess)? = nil,
        transferInputConsumer: (any VaultTransferInputConsumer)? = nil,
        referenceAuthority: (any VaultReferenceAuthority)? = nil,
        exportLeaseAccess: (any VaultExportLeaseAccess)? = nil,
        maximumBorrowDurationNanoseconds: UInt64 = 120_000_000_000
    ) throws {
        guard (1...Self.maximumBorrowDurationNanoseconds).contains(maximumBorrowDurationNanoseconds) else {
            throw ScopedVaultConfigurationError.invalidMaximumBorrowDuration
        }
        self.keychain = keychain
        self.clock = clock
        self.inputAccess = inputAccess
        self.transferInputAccess = transferInputAccess
        self.transferInputConsumer = transferInputConsumer
        self.referenceAuthority = referenceAuthority
        self.exportLeaseAccess = exportLeaseAccess
        self.maximumBorrowDuration = maximumBorrowDurationNanoseconds
        self.requiresReservationFence = false
    }

    /// Isolated service injection for host Keychain integration coverage. Callers outside this
    /// module cannot construct a Security namespace unrelated to the main application identity.
    init(
        realKeychainServiceIdentifier: String,
        clock: any MonotonicClock,
        inputAccess: (any VaultSecretInputAccess)? = nil,
        maximumBorrowDurationNanoseconds: UInt64 = 120_000_000_000
    ) throws {
        guard Self.isValidServiceIdentifier(realKeychainServiceIdentifier) else {
            throw ScopedVaultConfigurationError.invalidServiceIdentifier
        }
        guard (1...Self.maximumBorrowDurationNanoseconds).contains(maximumBorrowDurationNanoseconds) else {
            throw ScopedVaultConfigurationError.invalidMaximumBorrowDuration
        }
        let policy = ScopedVaultKeychainPolicy(serviceIdentifier: realKeychainServiceIdentifier)
        self.keychain = SystemScopedVaultKeychain(policy: policy)
        self.clock = clock
        self.inputAccess = inputAccess
        self.transferInputAccess = nil
        self.transferInputConsumer = nil
        self.referenceAuthority = nil
        self.exportLeaseAccess = nil
        self.maximumBorrowDuration = maximumBorrowDurationNanoseconds
        self.requiresReservationFence = false
    }

    /// Executes exactly one accepted vault command. Security queries and mutations are synchronous
    /// inside this actor, avoiding actor reentrancy while an item is being claimed or removed.
    public func vault(_ command: VaultCommand, authorization: VaultScope) async throws -> VaultReceipt {
        do {
            // Releasing a process-local claim must remain possible while admission is closed.
            if case .release(let lease) = command {
                try validate(command, authorization: authorization, at: clock.now())
                return try release(lease, command: command, authorization: authorization)
            }
            return try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                try validate(command, authorization: authorization, at: clock.now())
                switch command {
                case let .store(input, protectionClass):
                    return try store(input, protectionClass: protectionClass, command: command,
                                     authorization: authorization, admission: admission)
                case let .borrow(reference, operation, requestedDeadline):
                    try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
                    return try issueBorrow(
                        reference, operation: operation, requestedDeadline: requestedDeadline,
                        command: command, authorization: authorization
                    )
                case let .release(lease):
                    return try release(lease, command: command, authorization: authorization)
                case let .remove(reference, _):
                    try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
                    return try remove(reference, command: command, authorization: authorization)
                case let .export(lease):
                    let target = RecoveryPhysicalResourceIdentity.fromFileOutput(
                        owner: lease.owner, rootID: lease.rootID, scope: lease.scope,
                        resourceID: lease.stagedOutputID, generations: lease.generations
                    )
                    try admission.validate(target, scope: lease.scope, storage: .files)
                    return try export(lease, command: command, authorization: authorization)
                case let .consumeTransferInput(input):
                    // The one-shot input handle is not an exact persistent resource identity.
                    try admission.validate(nil, scope: input.scope)
                    return try consume(input, command: command, authorization: authorization)
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw normalize(error, operation: command.operation, scope: authorization.scope)
        }
    }

    /// Lends a secret only for the duration of a synchronous, nonescaping callback.
    /// A lease is single-claim. The actor does not suspend while the pointer is live, so release
    /// and revocation queue behind this call and cannot free its backing buffer prematurely.
    public func withBorrowedSecret(
        _ lease: VaultBorrowLease,
        authorization: VaultScope,
        using body: @Sendable (UnsafeRawBufferPointer) throws -> Void
    ) async throws {
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                try admission.validate(RecoveryPhysicalResourceIdentity.from(lease.reference), scope: lease.scope, storage: .vault)
                try lend(lease, authorization: authorization, using: body)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw normalize(error, operation: lease.operation, scope: lease.scope)
        }
    }

    private func lend(
        _ lease: VaultBorrowLease,
        authorization: VaultScope,
        using body: @Sendable (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let now = clock.now()
        try validate(.borrow(lease.reference, operation: lease.operation, leaseDeadline: lease.deadline), authorization: authorization, at: now)
        guard !Task.isCancelled else { throw failure(.cancelled, operation: lease.operation, scope: lease.scope, domain: .cancellation, certainty: .cancelled) }
        guard !lease.deadline.isExpired(at: now) else { throw failure(.deadlineExceeded, operation: lease.operation, scope: lease.scope) }
        guard leases[lease.id] == .available(lease), leaseByReference[lease.reference.id] == lease.id else {
            throw failure(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }

        // The vault owns the synchronous callback lifecycle. Claim once, and retire the lease
        // on every exit path (including read failure and a throwing callback). This actor method
        // contains no suspension, so the spent lease cannot be pruned while its callback is live.
        leases[lease.id] = .spent(lease)
        defer { finishLease(lease.id) }

        let namespace = try expectedNamespace(for: lease.reference, authorization: authorization)
        let account = try lookupAccount(for: lease.reference, namespace: namespace)
        try validate(.borrow(lease.reference, operation: lease.operation, leaseDeadline: lease.deadline), authorization: authorization, at: clock.now())
        switch keychain.copy(account: account, includeSecret: true) {
        case let .failure(status):
            throw securityFailure(status, operation: lease.operation, scope: lease.scope, missing: status == errSecItemNotFound)
        case let .success(item):
            guard try metadata(item, account: account, matches: lease.reference, namespace: namespace) else {
                throw failure(.integrityFailure, operation: lease.operation, scope: lease.scope)
            }
            guard var secret = item.secret, !secret.isEmpty, secret.count <= Self.maximumSecretBytes else {
                throw failure(.integrityFailure, operation: lease.operation, scope: lease.scope)
            }

            defer { secret.resetBytes(in: 0..<secret.count) }
            guard !Task.isCancelled else {
                throw failure(.cancelled, operation: lease.operation, scope: lease.scope, domain: .cancellation, certainty: .cancelled)
            }
            guard !lease.deadline.isExpired(at: clock.now()) else {
                throw failure(.deadlineExceeded, operation: lease.operation, scope: lease.scope)
            }

            do {
                try secret.withUnsafeBytes { bytes in
                    try body(bytes)
                }
            } catch {
                throw failure(.unknownOutcome, operation: lease.operation, scope: lease.scope, certainty: .unknown, retry: .afterReconciliation, recovery: .reconcileEffect)
            }

            if Task.isCancelled || lease.deadline.isExpired(at: clock.now()) {
                throw failure(.unknownOutcome, operation: lease.operation, scope: lease.scope, certainty: .unknown, retry: .afterReconciliation, recovery: .reconcileEffect)
            }
        }
    }

    // MARK: - Command implementations

    private func store(
        _ input: SecretInput,
        protectionClass: SecretProtectionClass,
        command: VaultCommand,
        authorization: VaultScope,
        admission: PrivateStoreResourceAdmission
    ) throws -> VaultReceipt {
        guard let inputAccess else {
            throw failure(.unavailable, operation: input.operation, scope: input.scope)
        }
        guard Self.allowedStore(owner: authorization.owner, purpose: input.purpose, protectionClass: protectionClass) else {
            throw failure(.userRejected, operation: input.operation, scope: input.scope, domain: .authorization)
        }

        var result: VaultReceipt.Outcome?
        var mutationSubmitted = false
        var definitiveFailure: Failure?
        do {
            try inputAccess.withSecretInput(input, authorization: authorization, at: clock.now()) { bytes, binding in
                guard !bytes.isEmpty, bytes.count <= Self.maximumSecretBytes else {
                    throw ScopedVaultError.invalidSecretLength
                }
                guard !Task.isCancelled else {
                    throw CancellationError()
                }
                let now = clock.now()
                try validate(command, authorization: authorization, at: now)
                guard !input.deadline.isExpired(at: now) else {
                    throw failure(.deadlineExceeded, operation: input.operation, scope: input.scope)
                }
                let namespace = try storeNamespace(for: input, protectionClass: protectionClass, binding: binding)
                let reference = try makeReference(input: input, protectionClass: protectionClass, namespace: namespace)
                try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
                let metadataData = try makeMetadata(reference: reference, inputID: input.id, namespace: namespace)
                let account = try lookupAccount(for: reference, namespace: namespace)

                // The accepted Domain has no replace operation. Store is create-only; a replacement
                // is a new immutable reference followed by owner promotion and explicit old-ref removal.
                mutationSubmitted = true
                let addResult = KeychainAddClassification.classify(
                    keychain.add(account: account, metadata: metadataData, secret: bytes)
                )
                switch addResult {
                case .success:
                    result = .stored(reference)
                    return

                case let .duplicate(status), let .uncertain(status):
                    switch keychain.copy(account: account, includeSecret: true) {
                    case var .success(existing):
                        defer {
                            if let count = existing.secret?.count, count > 0 {
                                existing.secret?.resetBytes(in: 0..<count)
                            }
                        }
                        guard try metadata(existing, account: account, matches: reference, namespace: namespace) else {
                            let value = failure(.integrityFailure, operation: input.operation, scope: input.scope, backendCode: Int(status))
                            definitiveFailure = value
                            throw value
                        }
                        guard Self.matchesSecret(existing.secret, submitted: bytes) else {
                            let value = failure(.integrityFailure, operation: input.operation, scope: input.scope, backendCode: Int(status))
                            definitiveFailure = value
                            throw value
                        }
                        // A duplicate or explicitly uncertain add is confirmed only when private
                        // readback matches both the expected reference metadata and exact bytes.
                        result = .stored(reference)
                    case let .failure(readStatus) where readStatus == errSecItemNotFound:
                        if case .duplicate(_) = addResult {
                            let value = failure(.integrityFailure, operation: input.operation, scope: input.scope, backendCode: Int(status))
                            definitiveFailure = value
                            throw value
                        }
                        result = .unknown(unknownFailure(operation: input.operation, scope: input.scope, backendCode: status))
                    case let .failure(readStatus):
                        if case .duplicate(_) = addResult {
                            let value = securityFailure(readStatus, operation: input.operation, scope: input.scope)
                            definitiveFailure = value
                            throw value
                        }
                        result = .unknown(unknownFailure(operation: input.operation, scope: input.scope, backendCode: readStatus))
                    }

                case let .authorizationFailure(status),
                     let .invalidParameters(status),
                     let .protectionOrAccessFailure(status),
                     let .definitiveFailure(status):
                    let value = securityFailure(status, operation: input.operation, scope: input.scope)
                    definitiveFailure = value
                    throw value
                }
            }
        } catch {
            if let outcome = result {
                return try receipt(command, authorization: authorization, outcome: outcome)
            }
            if let definitiveFailure { throw definitiveFailure }
            if mutationSubmitted {
                return try receipt(
                    command,
                    authorization: authorization,
                    outcome: .unknown(unknownFailure(operation: input.operation, scope: input.scope))
                )
            }
            throw normalize(error, operation: input.operation, scope: input.scope)
        }

        guard let result else {
            throw failure(.invariantViolation, operation: input.operation, scope: input.scope)
        }
        return try receipt(command, authorization: authorization, outcome: result)
    }

    private func issueBorrow(
        _ reference: SecretRef,
        operation: OperationIdentity,
        requestedDeadline: MonotonicDeadline,
        command: VaultCommand,
        authorization: VaultScope
    ) throws -> VaultReceipt {
        let now = clock.now()
        try validate(command, authorization: authorization, at: now)
        pruneExpiredLeases(at: now)
        guard leases.count < 512 else {
            throw failure(.unavailable, operation: operation, scope: reference.scope)
        }
        guard leaseByReference[reference.id] == nil else {
            throw failure(.unavailable, operation: operation, scope: reference.scope, retry: .safeRead)
        }
        let namespace = try expectedNamespace(for: reference, authorization: authorization)
        let account = try lookupAccount(for: reference, namespace: namespace)
        switch keychain.copy(account: account, includeSecret: false) {
        case let .failure(status):
            throw securityFailure(status, operation: operation, scope: reference.scope, missing: status == errSecItemNotFound)
        case let .success(item):
            guard try metadata(item, account: account, matches: reference, namespace: namespace) else {
                throw failure(.integrityFailure, operation: operation, scope: reference.scope)
            }
        }

        guard !Task.isCancelled else {
            throw failure(.cancelled, operation: operation, scope: reference.scope, domain: .cancellation, certainty: .cancelled)
        }
        let maxDeadline = try now.advanced(byNanoseconds: maximumBorrowDuration)
        let boundedDeadline = MonotonicDeadline(instant: min(requestedDeadline.instant, maxDeadline))
        guard !boundedDeadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, operation: operation, scope: reference.scope)
        }
        let lease = try VaultBorrowLease(
            id: UUID(),
            reference: reference,
            borrower: authorization.owner,
            operation: operation,
            scope: authorization.scope,
            generations: authorization.generations,
            deadline: boundedDeadline,
            issuedAt: clock.now()
        )
        leases[lease.id] = .available(lease)
        leaseByReference[reference.id] = lease.id
        return try receipt(command, authorization: authorization, outcome: .borrowed(lease))
    }

    private func release(
        _ lease: VaultBorrowLease,
        command: VaultCommand,
        authorization: VaultScope
    ) throws -> VaultReceipt {
        let now = clock.now()
        try validate(command, authorization: authorization, at: now)
        guard !Task.isCancelled else {
            throw failure(.cancelled, operation: lease.operation, scope: lease.scope, domain: .cancellation, certainty: .cancelled)
        }
        if leases[lease.id] == nil, releasedLeaseIDs.contains(lease.id) {
            return try receipt(command, authorization: authorization, outcome: .released(lease.reference))
        }
        guard leases[lease.id] != nil else {
            throw failure(.staleGeneration, operation: lease.operation, scope: lease.scope)
        }
        finishLease(lease.id)
        return try receipt(command, authorization: authorization, outcome: .released(lease.reference))
    }

    private func remove(
        _ reference: SecretRef,
        command: VaultCommand,
        authorization: VaultScope
    ) throws -> VaultReceipt {
        let operation = command.operation
        try validate(command, authorization: authorization, at: clock.now())
        let namespace = try expectedNamespace(for: reference, authorization: authorization)
        let account = try lookupAccount(for: reference, namespace: namespace)
        try validate(command, authorization: authorization, at: clock.now())
        switch keychain.copy(account: account, includeSecret: false) {
        case let .failure(status):
            throw securityFailure(status, operation: operation, scope: reference.scope, missing: status == errSecItemNotFound)
        case let .success(item):
            guard try metadata(item, account: account, matches: reference, namespace: namespace) else {
                throw failure(.integrityFailure, operation: operation, scope: reference.scope)
            }
        }

        guard !Task.isCancelled else {
            throw failure(.cancelled, operation: operation, scope: reference.scope, domain: .cancellation, certainty: .cancelled)
        }
        try validate(command, authorization: authorization, at: clock.now())
        let status = keychain.delete(account: account)
        if status == errSecSuccess {
            revokeLeases(for: reference.id)
            return try receipt(command, authorization: authorization, outcome: .removed(reference))
        }
        if status == errSecItemNotFound {
            revokeLeases(for: reference.id)
            throw securityFailure(status, operation: operation, scope: reference.scope, missing: true)
        }

        // Reconcile a failed delete without attributing an observed absence to this call.
        switch keychain.copy(account: account, includeSecret: false) {
        case let .failure(readStatus) where readStatus == errSecItemNotFound:
            revokeLeases(for: reference.id)
            return try receipt(
                command,
                authorization: authorization,
                outcome: .unknown(unknownFailure(operation: operation, scope: reference.scope, backendCode: status))
            )
        case let .success(item):
            if try metadata(item, account: account, matches: reference, namespace: namespace) {
                throw securityFailure(status, operation: operation, scope: reference.scope)
            }
            revokeLeases(for: reference.id)
            return try receipt(
                command,
                authorization: authorization,
                outcome: .unknown(unknownFailure(operation: operation, scope: reference.scope, backendCode: status))
            )
        case let .failure(readStatus):
            revokeLeases(for: reference.id)
            return try receipt(
                command,
                authorization: authorization,
                outcome: .unknown(unknownFailure(operation: operation, scope: reference.scope, backendCode: readStatus))
            )
        }
    }

    private func export(
        _ lease: ExportLease,
        command: VaultCommand,
        authorization: VaultScope
    ) throws -> VaultReceipt {
        guard let exportLeaseAccess else {
            throw failure(.unavailable, operation: lease.operation, scope: lease.scope)
        }
        do {
            try exportLeaseAccess.claim(lease, authorization: authorization, at: clock.now())
        } catch {
            throw normalize(error, operation: lease.operation, scope: lease.scope)
        }
        // This receipt confirms only the one-shot lease claim. The protected-file adapter still
        // owns output bytes, destination handling, and any independent readback.
        return try receipt(command, authorization: authorization, outcome: .exported(lease))
    }

    private func consume(
        _ input: ProtectedTransferInput,
        command: VaultCommand,
        authorization: VaultScope
    ) throws -> VaultReceipt {
        guard let transferInputAccess, let transferInputConsumer else {
            throw failure(.unavailable, operation: input.operation, scope: input.scope)
        }
        do {
            try transferInputAccess.withTransferInput(input, authorization: authorization, at: clock.now()) { bytes in
                guard !bytes.isEmpty, bytes.count <= 64 * 1_048_576 else {
                    throw ScopedVaultError.invalidSecretLength
                }
                guard !Task.isCancelled else { throw CancellationError() }
                try validate(command, authorization: authorization, at: clock.now())
                try transferInputConsumer.consume(bytes, input: input, authorization: authorization)
            }
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw failure(.cancelled, operation: input.operation, scope: input.scope, domain: .cancellation, certainty: .unknown, retry: .afterReconciliation, recovery: .reconcileEffect)
            }
            // A consumer may have accepted data before it failed. Preserve that uncertainty.
            return try receipt(
                command,
                authorization: authorization,
                outcome: .unknown(unknownFailure(operation: input.operation, scope: input.scope))
            )
        }
        return try receipt(command, authorization: authorization, outcome: .transferInputConsumed)
    }

    // MARK: - Validation and private metadata

    private func validate(_ command: VaultCommand, authorization: VaultScope, at now: MonotonicInstant) throws {
        do {
            try command.validate(authorization: authorization, at: now)
        } catch let value as Failure {
            throw value
        } catch {
            throw failure(.invalidInput, operation: command.operation, scope: authorization.scope)
        }
    }

    private func storeNamespace(
        for input: SecretInput,
        protectionClass: SecretProtectionClass,
        binding: VaultInputBinding
    ) throws -> VaultNamespaceBinding? {
        guard binding.issuer == input.issuer else {
            throw failure(.userRejected, operation: input.operation, scope: input.scope, domain: .authorization)
        }
        let namespace = binding.namespace
        let valid: Bool
        switch (input.intendedConsumer, input.purpose, protectionClass, namespace) {
        case (.accounts, .accountCredential, .accountCredential, nil):
            valid = input.scope.accountID != nil
        case (.anisette, .providerState, .providerState, let .provider(key)):
            valid = key.installationID == input.scope.installationID
                && Self.providerOwner(key.owner, matches: input.scope, operation: input.operation)
        case (.identities, .signingKey, .signingKey, .signingKeyFingerprint):
            valid = input.scope.accountID != nil && input.scope.teamID != nil
        case (.pairing, .pairingCredential, .pairingCredential, .pairing):
            valid = input.scope.deviceID != nil
        case (.accountTransfer, .accountTransfer, .transferMaterial, .accountTransfer):
            valid = input.scope.accountID != nil
        case (.backup, .backup, .backupMaterial, .backup):
            valid = true
        default:
            valid = false
        }
        guard valid else {
            throw failure(.invalidInput, operation: input.operation, scope: input.scope)
        }
        if input.purpose == .providerState && input.intendedConsumer != .anisette {
            throw failure(.userRejected, operation: input.operation, scope: input.scope, domain: .authorization)
        }
        return namespace
    }

    private func expectedNamespace(
        for reference: SecretRef,
        authorization: VaultScope
    ) throws -> VaultNamespaceBinding? {
        guard reference.owner == authorization.owner,
              reference.scope == authorization.scope,
              reference.generations == authorization.generations,
              authorization.allowedPurposes.contains(reference.purpose) else {
            throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
        }
        switch reference.purpose {
        case .accountCredential:
            guard authorization.owner == .accounts, reference.protectionClass == .accountCredential,
                  reference.scope.accountID != nil else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
            return nil
        case .providerState:
            guard authorization.owner == .anisette, reference.protectionClass == .providerState,
                  reference.scope.teamID == nil, reference.scope.deviceID == nil,
                  reference.scope.appID == nil, reference.scope.sourceID == nil else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
        case .signingKey:
            guard authorization.owner == .identities, reference.protectionClass == .signingKey,
                  reference.scope.accountID != nil, reference.scope.teamID != nil else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
        case .pairingCredential:
            guard authorization.owner == .pairing, reference.protectionClass == .pairingCredential,
                  reference.scope.deviceID != nil else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
        case .accountTransfer:
            guard authorization.owner == .accountTransfer, reference.protectionClass == .transferMaterial,
                  reference.scope.accountID != nil else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
        case .backup:
            guard authorization.owner == .backup, reference.protectionClass == .backupMaterial else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
        default:
            throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
        }

        guard let referenceAuthority else {
            throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
        }
        do {
            guard let namespace = try referenceAuthority.expectedNamespaceBinding(for: authorization, reference: reference) else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
            guard Self.namespace(namespace, matches: reference, authorization: authorization) else {
                throw failure(.integrityFailure, operation: authorization.operation, scope: authorization.scope)
            }
            return namespace
        } catch let failure as Failure {
            throw failure
        } catch {
            throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
        }
    }

    private func makeReference(
        input: SecretInput,
        protectionClass: SecretProtectionClass,
        namespace: VaultNamespaceBinding?
    ) throws -> SecretRef {
        let material = VaultReferenceMaterial(
            inputID: input.id,
            owner: input.intendedConsumer,
            purpose: input.purpose,
            scope: input.scope,
            generations: input.generations,
            protectionClass: protectionClass,
            namespace: VaultNamespaceRecord(binding: namespace)
        )
        let digest = try Self.digest(of: material)
        let referenceID = Self.uuid(from: digest)
        return SecretRef(
            id: referenceID,
            owner: input.intendedConsumer,
            purpose: input.purpose,
            scope: input.scope,
            generations: input.generations,
            protectionClass: protectionClass
        )
    }

    private func makeMetadata(reference: SecretRef, inputID: UUID, namespace: VaultNamespaceBinding?) throws -> Data {
        try Self.encode(VaultStoredMetadata(version: 1, inputID: inputID, namespace: VaultNamespaceRecord(binding: namespace), reference: reference))
    }

    private func metadata(
        _ item: ScopedVaultKeychainRecord,
        account: String,
        matches reference: SecretRef,
        namespace: VaultNamespaceBinding?
    ) throws -> Bool {
        guard item.attributes.itemClass == (kSecClassGenericPassword as String),
              item.attributes.serviceIdentifier == keychain.policy.serviceIdentifier,
              item.attributes.account == account,
              item.attributes.accessibility == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
              item.attributes.synchronizable == false,
              keychain.policy.synchronizable == false,
              keychain.policy.accessGroup == nil || item.attributes.accessGroup == keychain.policy.accessGroup else {
            return false
        }
        let data = item.metadata
        guard !data.isEmpty, data.count <= 16_384 else { return false }
        let value: VaultStoredMetadata
        do {
            value = try JSONDecoder().decode(VaultStoredMetadata.self, from: data)
        } catch {
            throw failure(.integrityFailure, operation: nil, scope: reference.scope)
        }
        guard value.version == 1,
              value.reference == reference,
              value.namespace == VaultNamespaceRecord(binding: namespace) else {
            return false
        }
        let material = VaultReferenceMaterial(
            inputID: value.inputID,
            owner: reference.owner,
            purpose: reference.purpose,
            scope: reference.scope,
            generations: reference.generations,
            protectionClass: reference.protectionClass,
            namespace: value.namespace
        )
        return Self.uuid(from: try Self.digest(of: material)) == reference.id
    }

    private func lookupAccount(for reference: SecretRef, namespace: VaultNamespaceBinding?) throws -> String {
        let value = VaultLookupMaterial(version: 1, reference: reference, namespace: VaultNamespaceRecord(binding: namespace))
        return try Self.digest(of: value).map { String(format: "%02x", $0) }.joined()
    }

    private static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(value)
        } catch {
            throw ScopedVaultError.metadataEncoding
        }
    }

    private static func digest<Value: Encodable>(of value: Value) throws -> [UInt8] {
        let data = try encode(value)
        return Array(SHA256.hash(data: data))
    }

    /// Compares a private Keychain readback to the exact submitted bytes without retaining a
    /// digest or exposing either buffer. The loop does not stop at the first differing byte.
    private static func matchesSecret(_ stored: Data?, submitted: UnsafeRawBufferPointer) -> Bool {
        guard let stored, stored.count == submitted.count else { return false }
        return stored.withUnsafeBytes { (storedBytes: UnsafeRawBufferPointer) in
            guard let storedBase = storedBytes.baseAddress,
                  let submittedBase = submitted.baseAddress else { return false }
            var difference: UInt8 = 0
            for index in 0..<submitted.count {
                difference |= storedBase.load(fromByteOffset: index, as: UInt8.self)
                    ^ submittedBase.load(fromByteOffset: index, as: UInt8.self)
            }
            return difference == 0
        }
    }

    private static func uuid(from digest: [UInt8]) -> UUID {
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func isValidServiceIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 200 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_").contains($0)
        }
    }

    private static func allowedStore(
        owner: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        protectionClass: SecretProtectionClass
    ) -> Bool {
        switch (owner, purpose, protectionClass) {
        case (.accounts, .accountCredential, .accountCredential),
             (.anisette, .providerState, .providerState),
             (.identities, .signingKey, .signingKey),
             (.pairing, .pairingCredential, .pairingCredential),
             (.accountTransfer, .accountTransfer, .transferMaterial),
             (.backup, .backup, .backupMaterial):
            true
        default:
            false
        }
    }

    private static func namespace(
        _ binding: VaultNamespaceBinding,
        matches reference: SecretRef,
        authorization: VaultScope
    ) -> Bool {
        switch (reference.owner, reference.purpose, reference.protectionClass, binding) {
        case (.anisette, .providerState, .providerState, let .provider(key)):
            key.installationID == reference.scope.installationID
                && Self.providerOwner(key.owner, matches: reference.scope, operation: authorization.operation)
        case (.identities, .signingKey, .signingKey, .signingKeyFingerprint):
            reference.scope.accountID != nil && reference.scope.teamID != nil
        case (.pairing, .pairingCredential, .pairingCredential, .pairing):
            reference.scope.deviceID != nil
        case (.accountTransfer, .accountTransfer, .transferMaterial, .accountTransfer):
            reference.scope.accountID != nil
        case (.backup, .backup, .backupMaterial, .backup):
            true
        default:
            false
        }
    }

    private static func providerOwner(
        _ owner: ProviderStateOwner,
        matches scope: Scope,
        operation: OperationIdentity
    ) -> Bool {
        guard scope.teamID == nil, scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil else { return false }
        return switch owner {
        case let .account(accountID):
            scope.accountID == accountID
        case let .loginAttempt(attemptID):
            scope.accountID == nil && operation.attemptID == attemptID
        }
    }

    // MARK: - Lease state and receipts

    private func pruneExpiredLeases(at now: MonotonicInstant) {
        let expired = leases.values.compactMap { state -> UUID? in
            guard case let .available(lease) = state, lease.deadline.isExpired(at: now) else { return nil }
            return lease.id
        }
        for id in expired { revokeLease(id) }
    }

    private func revokeLease(_ id: UUID) {
        if let state = leases.removeValue(forKey: id) {
            let lease: VaultBorrowLease
            switch state {
            case let .available(value), let .spent(value): lease = value
            }
            if leaseByReference[lease.reference.id] == id {
                leaseByReference.removeValue(forKey: lease.reference.id)
            }
        }
    }

    private func finishLease(_ id: UUID) {
        guard leases[id] != nil else { return }
        revokeLease(id)
        rememberReleasedLease(id)
    }

    private func revokeLeases(for referenceID: UUID) {
        if let id = leaseByReference[referenceID] { revokeLease(id) }
    }

    private func rememberReleasedLease(_ id: UUID) {
        releasedLeaseIDs.insert(id)
        releasedLeaseOrder.append(id)
        if releasedLeaseOrder.count > 512 {
            releasedLeaseIDs.remove(releasedLeaseOrder.removeFirst())
        }
    }

    private func receipt(
        _ command: VaultCommand,
        authorization: VaultScope,
        outcome: VaultReceipt.Outcome
    ) throws -> VaultReceipt {
        try VaultReceipt(command: command, owner: authorization.owner, outcome: outcome)
    }

    // MARK: - Failure mapping

    private func normalize(_ error: any Error, operation: OperationIdentity, scope: Scope) -> Failure {
        if let failure = error as? Failure,
           failure.operationID == nil || failure.operationID == operation.operationID,
           failure.attemptID == nil || failure.attemptID == operation.attemptID,
           failure.scope == nil || failure.scope == scope {
            return failure
        }
        if error is CancellationError || Task.isCancelled {
            return failure(.cancelled, operation: operation, scope: scope, domain: .cancellation, certainty: .cancelled)
        }
        if error as? ScopedVaultError == .invalidSecretLength {
            return failure(.invalidInput, operation: operation, scope: scope)
        }
        return failure(.unavailable, operation: operation, scope: scope)
    }

    private func securityFailure(
        _ status: OSStatus,
        operation: OperationIdentity,
        scope: Scope,
        missing: Bool = false
    ) -> Failure {
        if missing || status == errSecItemNotFound {
            return failure(.unavailable, operation: operation, scope: scope, backendCode: Int(status))
        }
        if status == errSecInteractionNotAllowed || status == errSecNotAvailable {
            return failure(.unavailable, operation: operation, scope: scope, domain: .security, backendCode: Int(status))
        }
        if status == errSecAuthFailed || status == errSecUserCanceled {
            return failure(.userRejected, operation: operation, scope: scope, domain: .authorization, backendCode: Int(status))
        }
        if status == errSecDecode {
            return failure(.integrityFailure, operation: operation, scope: scope, domain: .security, backendCode: Int(status))
        }
        if status == errSecParam {
            return failure(.invalidInput, operation: operation, scope: scope, domain: .security, backendCode: Int(status))
        }
        return failure(.backendFailure, operation: operation, scope: scope, domain: .security, backendCode: Int(status))
    }

    private func unknownFailure(
        operation: OperationIdentity,
        scope: Scope,
        backendCode: Int32? = nil
    ) -> Failure {
        failure(.unknownOutcome, operation: operation, scope: scope, certainty: .unknown, retry: .afterReconciliation, recovery: .reconcileEffect, backendCode: backendCode.map(Int.init))
    }

    private func failure(
        _ code: FailureCode,
        operation: OperationIdentity?,
        scope: Scope?,
        domain: FailureDomain = .persistence,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        backendCode: Int? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: code == .unknownOutcome ? .observing : .validating,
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

// MARK: - Private Infrastructure implementation details

private enum KeychainAddClassification {
    case success
    case duplicate(OSStatus)
    case uncertain(OSStatus)
    case authorizationFailure(OSStatus)
    case invalidParameters(OSStatus)
    case protectionOrAccessFailure(OSStatus)
    case definitiveFailure(OSStatus)

    static func classify(_ result: ScopedVaultKeychainAddResult) -> Self {
        switch result {
        case let .uncertainAfterPossibleCommit(status):
            return .uncertain(status)
        case let .status(status):
            switch status {
            case errSecSuccess:
                return .success
            case errSecDuplicateItem:
                return .duplicate(status)
            case errSecAuthFailed, errSecUserCanceled:
                return .authorizationFailure(status)
            case errSecParam:
                return .invalidParameters(status)
            case errSecInteractionNotAllowed, errSecNotAvailable:
                return .protectionOrAccessFailure(status)
            default:
                return .definitiveFailure(status)
            }
        }
    }
}

private enum BorrowLeaseState: Equatable {
    case available(VaultBorrowLease)
    case spent(VaultBorrowLease)
}

private enum ScopedVaultError: Error, Equatable {
    case invalidSecretLength
    case metadataEncoding
}

private struct VaultReferenceMaterial: Codable {
    let version: Int
    let inputID: UUID
    let owner: ProtectedValueOwner
    let purpose: ProtectedValuePurpose
    let scope: Scope
    let generations: ContextGenerations
    let protectionClass: SecretProtectionClass
    let namespace: VaultNamespaceRecord

    init(
        inputID: UUID,
        owner: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        scope: Scope,
        generations: ContextGenerations,
        protectionClass: SecretProtectionClass,
        namespace: VaultNamespaceRecord
    ) {
        self.version = 1
        self.inputID = inputID
        self.owner = owner
        self.purpose = purpose
        self.scope = scope
        self.generations = generations
        self.protectionClass = protectionClass
        self.namespace = namespace
    }
}

private struct VaultNamespaceRecord: Codable, Equatable {
    enum Kind: String, Codable {
        case none
        case provider
        case signingKeyFingerprint
        case pairing
        case accountTransfer
        case backup
    }

    let kind: Kind
    let providerKey: ProviderStateKey?
    let signingKeyFingerprint: PublicKeyFingerprint?
    let pairingIdentity: PairingRecordIdentity?
    let pairingProtocol: String?
    let accountTransferID: AccountTransferCandidateID?
    let backupID: BackupID?

    init(binding: VaultNamespaceBinding?) {
        switch binding {
        case nil:
            self.kind = .none
            self.providerKey = nil
            self.signingKeyFingerprint = nil
            self.pairingIdentity = nil
            self.pairingProtocol = nil
            self.accountTransferID = nil
            self.backupID = nil
        case let .provider(id):
            self.kind = .provider
            self.providerKey = id
            self.signingKeyFingerprint = nil
            self.pairingIdentity = nil
            self.pairingProtocol = nil
            self.accountTransferID = nil
            self.backupID = nil
        case let .signingKeyFingerprint(fingerprint):
            self.kind = .signingKeyFingerprint
            self.providerKey = nil
            self.signingKeyFingerprint = fingerprint
            self.pairingIdentity = nil
            self.pairingProtocol = nil
            self.accountTransferID = nil
            self.backupID = nil
        case let .pairing(identity, protocolKind):
            self.kind = .pairing
            self.providerKey = nil
            self.signingKeyFingerprint = nil
            self.pairingIdentity = identity
            self.pairingProtocol = protocolKind.rawValue
            self.accountTransferID = nil
            self.backupID = nil
        case let .accountTransfer(id):
            self.kind = .accountTransfer
            self.providerKey = nil
            self.signingKeyFingerprint = nil
            self.pairingIdentity = nil
            self.pairingProtocol = nil
            self.accountTransferID = id
            self.backupID = nil
        case let .backup(id):
            self.kind = .backup
            self.providerKey = nil
            self.signingKeyFingerprint = nil
            self.pairingIdentity = nil
            self.pairingProtocol = nil
            self.accountTransferID = nil
            self.backupID = id
        }
    }
}

private struct VaultStoredMetadata: Codable {
    let version: Int
    let inputID: UUID
    let namespace: VaultNamespaceRecord
    let reference: SecretRef
}

private struct VaultLookupMaterial: Codable {
    let version: Int
    let reference: SecretRef
    let namespace: VaultNamespaceRecord
}

private struct SystemVaultClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

enum ScopedVaultAccessibility: Equatable, Sendable {
    case afterFirstUnlockThisDeviceOnly
}

struct ScopedVaultKeychainPolicy: Equatable, Sendable {
    let serviceIdentifier: String
    let accessibility: ScopedVaultAccessibility = .afterFirstUnlockThisDeviceOnly
    let synchronizable = false
    let accessGroup: String? = nil
    #if os(macOS)
    let useDataProtectionKeychain = true
    #else
    let useDataProtectionKeychain = false
    #endif
}

struct ScopedVaultKeychainRecord: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let metadata: Data
    var secret: Data?
    let attributes: ScopedVaultKeychainAttributes

    var description: String { "ScopedVaultKeychainRecord(<redacted>)" }
    var debugDescription: String { description }
}

struct ScopedVaultKeychainAttributes: Sendable {
    let itemClass: String
    let serviceIdentifier: String
    let account: String
    let accessibility: String?
    let synchronizable: Bool
    let accessGroup: String?
}

enum ScopedVaultKeychainResult: Sendable {
    case success(ScopedVaultKeychainRecord)
    case failure(OSStatus)
}

protocol ScopedVaultKeychainClient: Sendable {
    var policy: ScopedVaultKeychainPolicy { get }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult
    func delete(account: String) -> OSStatus
}

/// A private Infrastructure boundary for write outcomes. The production Security adapter can
/// report only the status returned by `SecItemAdd`; it does not infer a possible commit from an
/// arbitrary error code. An adapter may report uncertainty only when it has independent evidence
/// that the write could have committed before the result became unavailable.
enum ScopedVaultKeychainAddResult: Sendable {
    case status(OSStatus)
    case uncertainAfterPossibleCommit(OSStatus)
}

private struct SystemScopedVaultKeychain: ScopedVaultKeychainClient {
    let policy: ScopedVaultKeychainPolicy

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        guard let secretData = CFDataCreate(
            kCFAllocatorDefault,
            secret.baseAddress?.assumingMemoryBound(to: UInt8.self),
            secret.count
        ) else {
            return .status(errSecAllocate)
        }
        var attributes = baseQuery(account: account)
        attributes[kSecAttrGeneric as String] = metadata as CFData
        attributes[kSecValueData as String] = secretData
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecAttrSynchronizable as String] = kCFBooleanFalse
        return .status(SecItemAdd(attributes as CFDictionary, nil))
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        if includeSecret { query[kSecReturnData as String] = kCFBooleanTrue }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return .failure(status) }
        guard let attributes = result as? [String: Any],
              let metadata = attributes[kSecAttrGeneric as String] as? Data else {
            return .failure(errSecDecode)
        }
        let secret = attributes[kSecValueData as String] as? Data
        if includeSecret && secret == nil { return .failure(errSecDecode) }
        let returnedAttributes = ScopedVaultKeychainAttributes(
            itemClass: attributes[kSecClass as String] as? String ?? "",
            serviceIdentifier: attributes[kSecAttrService as String] as? String ?? "",
            account: attributes[kSecAttrAccount as String] as? String ?? "",
            accessibility: attributes[kSecAttrAccessible as String] as? String,
            synchronizable: attributes[kSecAttrSynchronizable as String] as? Bool ?? false,
            accessGroup: attributes[kSecAttrAccessGroup as String] as? String
        )
        return .success(ScopedVaultKeychainRecord(metadata: metadata, secret: secret, attributes: returnedAttributes))
    }

    func delete(account: String) -> OSStatus {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: policy.serviceIdentifier,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
        // Explicit omission of kSecAttrAccessGroup keeps the item's access group at the app's
        // default entitlement boundary. It is never placed in the widget/helper shared group.
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue
        #endif
        return query
    }
}
