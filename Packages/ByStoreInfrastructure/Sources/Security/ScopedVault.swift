import ByStoreDomain
import CoreFoundation
import CryptoKit
import Dispatch
import Foundation
import LocalAuthentication
import Security
#if canImport(UIKit)
import UIKit
#endif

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

/// A one-operation slot for material decoded inside M06 Infrastructure. It does not expose a
/// general-purpose input registry and clears its only buffer after the exact store callback.
private final class DerivedIdentitySecretSlot: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private let expected: SecretInput
    private let namespace: VaultNamespaceBinding?
    private var bytes: Data?

    init(input: SecretInput, bytes: Data, namespace: VaultNamespaceBinding?) {
        expected = input
        self.bytes = bytes
        self.namespace = namespace
    }

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        guard input == expected,
              authorization.owner == .identities,
              authorization.operation == input.operation,
              authorization.scope == input.scope,
              authorization.generations == input.generations,
              authorization.allowedActions.contains(.store),
              authorization.allowedPurposes.contains(input.purpose) else {
            throw ScopedVaultError.invalidSecretLength
        }
        try input.validate(
            issuer: .identities,
            consumer: .identities,
            purpose: input.purpose,
            operation: input.operation,
            scope: input.scope,
            generations: input.generations,
            at: now
        )
        lock.lock()
        guard var claimed = bytes else {
            lock.unlock()
            throw ScopedVaultError.invalidSecretLength
        }
        bytes = nil
        lock.unlock()
        defer { if !claimed.isEmpty { claimed.resetBytes(in: 0..<claimed.count) } }
        try claimed.withUnsafeBytes { raw in
            try body(raw, VaultInputBinding(issuer: .identities, namespace: namespace))
        }
    }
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
public actor ScopedVault: LaunchVaultObservationPort {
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
    private var leaseEpoch: UInt64 = 1
    private var metadataEpoch: UInt64 = 1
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

    /// Reads only the presence of items in the existing private service under the exact M17
    /// installation admission. A surviving item does not grant access or establish ownership.
    public func observeLaunchVault(_ request: LaunchVaultRequest) async throws -> LaunchVaultObservation {
        try request.validate(at: clock.now())
        let protectionEpoch = keychain.protectionEpoch
        let initiallyAvailable = await keychain.launchProtectedDataAvailable()
        try request.validate(at: clock.now())
        guard initiallyAvailable else { throw request.failure(.unavailable) }

        let observation = try await PrivateStoreProcessGate.shared.withResourceAdmission(
            scope: request.scope, requireLoaded: requiresReservationFence
        ) { _ in
            try request.validate(at: clock.now())
            guard keychain.protectionEpoch == protectionEpoch else { throw request.failure(.staleGeneration) }
            let status = keychain.launchPresenceStatus()
            let presence: LaunchVaultObservation.Presence
            switch status {
            case errSecSuccess: presence = .itemsPresent
            case errSecItemNotFound: presence = .empty
            case errSecDecode: throw request.failure(.integrityFailure)
            case errSecAuthFailed, errSecMissingEntitlement, errSecNoAccessForItem, errSecUserCanceled:
                throw request.failure(.userRejected)
            default: throw request.failure(.unavailable)
            }
            return try LaunchVaultObservation(request: request, presence: presence, observedAt: clock.now())
        }

        let stillAvailable = await keychain.launchProtectedDataAvailable()
        try observation.validate(for: request, at: clock.now())
        guard stillAvailable else { throw request.failure(.unavailable) }
        guard keychain.protectionEpoch == protectionEpoch else { throw request.failure(.staleGeneration) }
        return observation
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
                    let identity = RecoveryPhysicalResourceIdentity.from(reference)
                    try admission.validate(identity, scope: reference.scope, storage: .vault)
                    if reference.purpose == .signingKey {
                        try admission.validateSigningKeyAccess(reference)
                    }
                    return try issueBorrow(
                        reference, operation: operation, requestedDeadline: requestedDeadline,
                        command: command, authorization: authorization
                    )
                case let .release(lease):
                    return try release(lease, command: command, authorization: authorization)
                case let .remove(reference, _):
                    try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
                    try admission.validateAcquisitionKeyAccess(reference)
                    try admission.validateAccountTransferSecretRemoval(reference, operation: command.operation)
                    // Certificate DER is retained for historical signatures and its authoritative
                    // association lives in the M06 identity record. A generic vault command has
                    // no M06 invalidation receipt, so deletion is only available to the existing
                    // reservation-admitted recovery path below.
                    guard reference.purpose != .identityCertificateMaterial else {
                        throw failure(.userRejected, operation: command.operation, scope: reference.scope,
                                      domain: .authorization)
                    }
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

    /// M06's decoder may stage only the two exact objects that become part of a candidate.
    /// The material is routed through the existing VaultCommand.store path, admission gate,
    /// namespace validation, Keychain policy and receipt classification.
    func prepareDecodedIdentityReference(
        inputID: UUID, purpose: ProtectedValuePurpose, namespace: VaultNamespaceBinding?,
        operation: OperationIdentity, scope: Scope, generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) throws -> SecretRef {
        guard purpose == .signingKey || purpose == .identityCertificateMaterial,
              (purpose == .signingKey) == (namespace != nil) else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let input = SecretInput(id: inputID, issuer: .identities, intendedConsumer: .identities,
            purpose: purpose, operation: operation, scope: scope, generations: generations, deadline: deadline)
        return try makeReference(input: input, protectionClass: purpose == .signingKey
            ? .signingKey : .identityCertificateMaterial, namespace: namespace)
    }

    func prepareAccountTransferReference(
        _ input: SecretInput, candidate: AccountTransferCandidateID
    ) throws -> SecretRef {
        guard input.scope.accountID != nil else {
            throw failure(.invalidInput, operation: input.operation, scope: input.scope)
        }
        try input.validate(issuer: .accountTransfer, consumer: .accountTransfer, purpose: .accountTransfer,
                           operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        return try makeReference(input: input, protectionClass: .transferMaterial, namespace: .accountTransfer(candidate))
    }

    /// M03 and M04 may reserve their own exact transfer destination before a vault write.
    func prepareAccountTransferOwnerReference(
        _ input: SecretInput, protectionClass: SecretProtectionClass, namespace: VaultNamespaceBinding?
    ) throws -> SecretRef {
        let owner = input.issuer
        let purpose = input.purpose
        switch (owner, purpose, protectionClass) {
        case (.accounts, .accountCredential, .accountCredential), (.anisette, .providerState, .providerState):
            break
        default:
            throw failure(.userRejected, operation: input.operation, scope: input.scope)
        }
        try input.validate(issuer: owner, consumer: owner, purpose: purpose, operation: input.operation,
                           scope: input.scope, generations: input.generations, at: clock.now())
        guard Self.validNamespace(VaultNamespaceRecord(binding: namespace), for: purpose) else {
            throw failure(.userRejected, operation: input.operation, scope: input.scope)
        }
        return try makeReference(input: input, protectionClass: protectionClass, namespace: namespace)
    }

    /// M06 rechecks the exact create-only staged key without exposing a signing borrow.
    /// The namespace is reconstructed from the validated candidate, never read from a caller's
    /// opaque reference. Normal signing and removal still require the reference authority.
    func verifyStagedDecodedIdentityKey(_ reference: SecretRef, inputID: UUID,
        fingerprint: PublicKeyFingerprint, operation: OperationIdentity, deadline: MonotonicDeadline) async throws {
        let namespace = VaultNamespaceBinding.signingKeyFingerprint(fingerprint)
        let expected = try prepareDecodedIdentityReference(inputID: inputID, purpose: .signingKey, namespace: namespace,
            operation: operation, scope: reference.scope, generations: reference.generations, deadline: deadline)
        guard reference == expected else {
            throw failure(.integrityFailure, operation: operation, scope: reference.scope)
        }
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: reference.scope,
            requireLoaded: requiresReservationFence) { admission in
            try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
            guard !Task.isCancelled else {
                throw failure(.cancelled, operation: operation, scope: reference.scope, domain: .cancellation, certainty: .cancelled)
            }
            guard !deadline.isExpired(at: clock.now()) else {
                throw failure(.deadlineExceeded, operation: operation, scope: reference.scope)
            }
            let account = try lookupAccount(for: reference, namespace: namespace)
            guard case .success(let item) = keychain.copy(account: account, includeSecret: false),
                  try metadata(item, account: account, matches: reference, namespace: namespace) else {
                throw failure(.integrityFailure, operation: operation, scope: reference.scope)
            }
        }
    }

    /// Revalidates the bytes behind the protected acquisition reference without borrowing
    /// the pending key for signing or returning a private-key buffer to M06.
    func verifyAcquiredIdentityKey(_ reference: SecretRef, inputID: UUID, fingerprint: PublicKeyFingerprint,
        certificate: Data, operation: OperationIdentity, deadline: MonotonicDeadline) async throws {
        let namespace = VaultNamespaceBinding.signingKeyFingerprint(fingerprint)
        let expected = try prepareDecodedIdentityReference(inputID: inputID, purpose: .signingKey, namespace: namespace,
            operation: operation, scope: reference.scope, generations: reference.generations, deadline: deadline)
        guard reference == expected else {
            throw failure(.integrityFailure, operation: operation, scope: reference.scope)
        }
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: reference.scope,
            requireLoaded: requiresReservationFence) { admission in
            try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
            let account = try lookupAccount(for: reference, namespace: namespace)
            guard case .success(var item) = keychain.copy(account: account, includeSecret: true),
                  try metadata(item, account: account, matches: reference, namespace: namespace),
                  var privateKey = item.secret else {
                throw failure(.integrityFailure, operation: operation, scope: reference.scope)
            }
            item.secret = nil
            defer { privateKey.resetBytes(in: 0..<privateKey.count) }
            try privateKey.withUnsafeBytes {
                try ProtectedPKCS12Codec.validateExportableKey($0, certificate: certificate, deadline: deadline,
                    operation: operation, scope: reference.scope)
            }
        }
    }

    func storeDecodedIdentityMaterial(
        _ material: Data,
        inputID: UUID,
        purpose: ProtectedValuePurpose,
        namespace: VaultNamespaceBinding?,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) async throws -> VaultReceipt {
        guard purpose == .signingKey || purpose == .identityCertificateMaterial,
              (purpose == .signingKey) == (namespace != nil),
              !material.isEmpty,
              material.count <= Self.maximumSecretBytes else {
            throw failure(.invalidInput, operation: operation, scope: scope)
        }
        let protectionClass: SecretProtectionClass = purpose == .signingKey
            ? .signingKey : .identityCertificateMaterial
        let input = SecretInput(
            id: inputID,
            issuer: .identities,
            intendedConsumer: .identities,
            purpose: purpose,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        )
        let command = VaultCommand.store(input, protectionClass: protectionClass)
        let authorization = try VaultScope(
            owner: .identities,
            operation: operation,
            scope: scope,
            generations: generations,
            allowedActions: [.store],
            allowedPurposes: [purpose],
            deadline: deadline
        )
        let slot = DerivedIdentitySecretSlot(input: input, bytes: material, namespace: namespace)
        do {
            return try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: scope, requireLoaded: requiresReservationFence
            ) { admission in
                try self.validate(command, authorization: authorization, at: self.clock.now())
                return try self.store(
                    input,
                    protectionClass: protectionClass,
                    command: command,
                    authorization: authorization,
                    admission: admission,
                    inputAccessOverride: slot,
                    requireReadback: true
                )
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw normalize(error, operation: operation, scope: scope)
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
                let identity = RecoveryPhysicalResourceIdentity.from(lease.reference)
                try admission.validate(identity, scope: lease.scope, storage: .vault)
                if lease.reference.purpose == .signingKey {
                    try admission.validateSigningKeyAccess(lease.reference)
                }
                try lend(lease, authorization: authorization, using: body)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw normalize(error, operation: lease.operation, scope: lease.scope)
        }
    }

    /// M06 supplies the exact binding read from its current owner row. Use the same
    /// admission, lease consumption and metadata checks as an ordinary vault borrow.
    func withOwnerBoundSigningKey(_ binding: IdentityKeyBindingRecord, authorization: VaultScope,
                                  using body: @Sendable (UnsafeRawBufferPointer) throws -> Void) async throws {
        let reference = binding.keyReference
        let operation = authorization.operation
        let namespace = VaultNamespaceBinding.signingKeyFingerprint(binding.identity.signingKey.publicKeyFingerprint)
        let command = VaultCommand.borrow(reference, operation: operation, leaseDeadline: authorization.deadline)
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(
                scope: authorization.scope, requireLoaded: requiresReservationFence
            ) { admission in
                try validate(command, authorization: authorization, at: clock.now())
                guard Self.namespace(namespace, matches: reference, authorization: authorization) else {
                    throw failure(.integrityFailure, operation: operation, scope: reference.scope)
                }
                if referenceAuthority != nil, try expectedNamespace(for: reference, authorization: authorization) != namespace {
                    throw failure(.staleGeneration, operation: operation, scope: reference.scope)
                }
                try admission.validate(RecoveryPhysicalResourceIdentity.from(reference), scope: reference.scope, storage: .vault)
                try admission.validateSigningKeyAccess(reference)
                let receipt = try issueBorrow(reference, operation: operation, requestedDeadline: authorization.deadline,
                    command: command, authorization: authorization, boundNamespace: namespace)
                guard case .borrowed(let lease) = receipt.outcome else {
                    throw failure(.unavailable, operation: operation, scope: reference.scope)
                }
                defer { if leases[lease.id] != nil { finishLease(lease.id) } }
                try lend(lease, authorization: authorization, boundNamespace: namespace, using: body)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw normalize(error, operation: operation, scope: reference.scope)
        }
    }

    /// Reads only the registered service's Keychain attributes. The owner-binding list is an
    /// immutable PrivateStore snapshot for the same recovery view; this method never receives a
    /// VaultScope and cannot borrow, add, update, or delete a credential.
    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition,
        registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?,
        limit: Int
    ) throws -> ScopedVaultRecoveryMetadataPage {
        guard leaseEpoch > 0, metadataEpoch > 0 else {
            return ScopedVaultRecoveryMetadataPage(
                entries: [], revision: 0, nextAccount: nil, scannedCount: 0,
                leaseEpoch: leaseEpoch, protectionEpoch: keychain.protectionEpoch,
                metadataEpoch: metadataEpoch, issue: .stale
            )
        }
        guard partition.storage == .vault,
              (1...RecoveryInventoryPage<RecoveryStorageEntry>.capacity).contains(limit),
              registeredBindings.allSatisfy({ $0.installationID == partition.scope.installationID }) else {
            return ScopedVaultRecoveryMetadataPage(
                entries: [], revision: 0, nextAccount: nil, scannedCount: 0,
                leaseEpoch: leaseEpoch, protectionEpoch: keychain.protectionEpoch,
                metadataEpoch: metadataEpoch, issue: .unsupportedFamily
            )
        }
        if Task.isCancelled {
            throw failure(.cancelled, operation: nil, scope: partition.scope,
                          domain: .cancellation, certainty: .cancelled)
        }

        let leaseEpochAtStart = leaseEpoch
        let protectionEpochAtStart = keychain.protectionEpoch
        let metadataEpochAtStart = metadataEpoch
        let result = keychain.inventoryMetadata(afterAccount: afterAccount, limit: limit)
        guard !Task.isCancelled else {
            throw failure(.cancelled, operation: nil, scope: partition.scope,
                          domain: .cancellation, certainty: .cancelled)
        }
        let protectionEpochAtEnd = keychain.protectionEpoch
        guard leaseEpoch == leaseEpochAtStart,
              protectionEpochAtStart == protectionEpochAtEnd,
              metadataEpoch == metadataEpochAtStart else {
            return ScopedVaultRecoveryMetadataPage(
                entries: [], revision: 0, nextAccount: nil, scannedCount: 0,
                leaseEpoch: leaseEpoch, protectionEpoch: protectionEpochAtEnd,
                metadataEpoch: metadataEpoch, issue: .stale
            )
        }

        let items: [ScopedVaultKeychainInventoryItem]
        let revision: UInt64
        let nextAccount: String?
        switch result {
        case .failure(let status):
            return ScopedVaultRecoveryMetadataPage(
                entries: [], revision: 0, nextAccount: nil, scannedCount: 0,
                leaseEpoch: leaseEpochAtStart, protectionEpoch: protectionEpochAtEnd,
                metadataEpoch: metadataEpochAtStart, issue: Self.inventoryIssue(for: status)
            )
        case .page(let pageItems, let pageRevision, let cursor):
            items = pageItems
            revision = pageRevision
            nextAccount = cursor
        }

        guard items.count <= limit, revision > 0,
              Set(items.map(\.attributes.account)).count == items.count else {
            return ScopedVaultRecoveryMetadataPage(
                entries: [], revision: revision, nextAccount: nil, scannedCount: UInt64(items.count),
                leaseEpoch: leaseEpochAtStart, protectionEpoch: protectionEpochAtEnd,
                metadataEpoch: metadataEpochAtStart, issue: .corrupt
            )
        }

        var entries: [RecoveryStorageEntry] = []
        var issue: RecoveryInventoryIssue?
        var previousAccount = afterAccount
        var seenPhysicalIDs = Set<UUID>()
        for item in items {
            let account = item.attributes.account
            guard !account.isEmpty, previousAccount.map({ account > $0 }) ?? true else {
                issue = .stale
                break
            }
            previousAccount = account
            guard item.metadata.count <= 16_384,
                  item.attributes.itemClass == (kSecClassGenericPassword as String),
                  item.attributes.serviceIdentifier == keychain.policy.serviceIdentifier,
                  item.attributes.accessibility == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String),
                  !item.attributes.synchronizable,
                  keychain.policy.synchronizable == false,
                  keychain.policy.accessGroup == nil || item.attributes.accessGroup == keychain.policy.accessGroup else {
                issue = .corrupt
                continue
            }

            let stored: VaultStoredMetadata
            do {
                stored = try JSONDecoder().decode(VaultStoredMetadata.self, from: item.metadata)
                guard try Self.encode(stored) == item.metadata else {
                    issue = .corrupt
                    continue
                }
            } catch {
                issue = .corrupt
                continue
            }
            guard stored.version == 1,
                  Self.validNamespace(stored.namespace, for: stored.reference.purpose) else {
                issue = .corrupt
                continue
            }

            let reference = stored.reference
            let namespaceDigestBytes: [UInt8]
            let expectedAccount: String
            do {
                let referenceMaterial = VaultReferenceMaterial(
                    inputID: stored.inputID,
                    owner: reference.owner,
                    purpose: reference.purpose,
                    scope: reference.scope,
                    generations: reference.generations,
                    protectionClass: reference.protectionClass,
                    namespace: stored.namespace
                )
                guard Self.uuid(from: try Self.digest(of: referenceMaterial)) == reference.id else {
                    issue = .corrupt
                    continue
                }
                namespaceDigestBytes = try Self.digest(of: stored.namespace)
                let lookup = VaultLookupMaterial(version: 1, reference: reference, namespace: stored.namespace)
                expectedAccount = try Self.digest(of: lookup).map { String(format: "%02x", $0) }.joined()
            } catch {
                issue = .corrupt
                continue
            }
            guard expectedAccount == account else {
                issue = .corrupt
                continue
            }

            guard let family = Self.family(for: reference) else {
                issue = .unknownOwner
                continue
            }
            let namespaceDigest = namespaceDigestBytes.map { String(format: "%02x", $0) }.joined()
            let actualIdentity: RecoveryPhysicalResourceIdentity
            do {
                actualIdentity = try RecoveryPhysicalResourceIdentity(
                    family: family, storage: .vault, namespaceDigest: namespaceDigest,
                    scope: reference.scope, generations: reference.generations, resourceID: reference.id
                )
            } catch {
                issue = .corrupt
                continue
            }

            guard reference.scope.installationID == partition.scope.installationID else {
                issue = .unknownOwner
                continue
            }
            let samePhysicalBindings = registeredBindings.filter { $0.conflicts(with: actualIdentity) }
            let hasConflictingBinding = samePhysicalBindings.contains {
                $0.family != family || $0.owner != reference.owner || $0.scope != reference.scope
                    || ($0.namespaceDigest != nil && $0.namespaceDigest != namespaceDigest)
            }
            if reference.owner != partition.owner || family != partition.family || reference.scope != partition.scope {
                // A retained owner binding can omit the namespace digest. That still protects
                // the exact ID and scope and supplies no evidence of a conflicting namespace.
                if hasConflictingBinding || samePhysicalBindings.contains(where: { $0.generations != reference.generations }) {
                    issue = .conflicting
                }
                continue
            }

            guard seenPhysicalIDs.insert(reference.id).inserted else {
                issue = .conflicting
                continue
            }
            let exactBindings = samePhysicalBindings.filter {
                $0.family == family && $0.owner == reference.owner && $0.scope == reference.scope
                    && $0.generations == reference.generations
                    && ($0.namespaceDigest == nil || $0.namespaceDigest == namespaceDigest)
            }
            let hasStaleGeneration = samePhysicalBindings.contains {
                $0.family == family && $0.owner == reference.owner && $0.scope == reference.scope
                    && $0.generations != reference.generations
            }
            let generation: RecoveryStorageEntry.Generation
            let lease: RecoveryStorageEntry.Lease
            if !exactBindings.isEmpty {
                generation = .current
                lease = leaseByReference[reference.id].flatMap { leases[$0] } == nil ? .unleased : .activeOrDraining
            } else if hasStaleGeneration {
                generation = .stale
                lease = .unavailable
                issue = .stale
            } else {
                generation = .unavailable
                lease = .unavailable
                issue = .unknownOwner
            }
            if hasConflictingBinding {
                issue = .conflicting
            }
            do {
                let digest = try SHA256Digest(bytes: Data(namespaceDigestBytes))
                let resource = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
                entries.append(try RecoveryStorageEntry(resource: resource, state: .stored,
                                                        generation: generation, lease: lease))
            } catch {
                issue = .corrupt
            }
        }

        if let nextAccount {
            if items.isEmpty || nextAccount != items.last?.attributes.account
                || !(previousAccount.map({ nextAccount >= $0 }) ?? true) {
                issue = .stale
            }
        }
        return ScopedVaultRecoveryMetadataPage(
            entries: entries, revision: revision, nextAccount: nextAccount,
            scannedCount: UInt64(items.count), leaseEpoch: leaseEpochAtStart,
            protectionEpoch: protectionEpochAtEnd, metadataEpoch: metadataEpochAtStart, issue: issue
        )
    }

    func recoveryMetadataEpochs() -> ScopedVaultRecoveryEpochs {
        ScopedVaultRecoveryEpochs(lease: leaseEpoch, protection: keychain.protectionEpoch, metadata: metadataEpoch)
    }

    /// Performs an exact, reservation-admitted P18 Vault removal and metadata-only readback.
    /// Completion requires both a successful exact remove result and an independent post-call
    /// observation that the same namespaced item is absent. Absence after an error is uncertain.
    func dispatchReservedCleanup(
        _ identity: ResourceCleanupIdentity,
        deadline: MonotonicDeadline,
        expectedEpochs: ScopedVaultRecoveryEpochs,
        admission: PrivateStoreResourceAdmission
    ) throws -> ResourceCleanupBackendObservation {
        guard case .vault(let reference, _) = identity.resource.reference else {
            throw failure(.invalidInput, operation: identity.operation,
                          scope: identity.resource.key.partition.scope)
        }
        let authorization = try VaultScope(
            owner: reference.owner,
            operation: identity.operation,
            scope: reference.scope,
            generations: reference.generations,
            allowedActions: [.remove],
            allowedPurposes: [reference.purpose],
            deadline: deadline
        )
        let command = VaultCommand.remove(reference, operation: identity.operation)
        try validate(command, authorization: authorization, at: clock.now())
        guard recoveryMetadataEpochs() == expectedEpochs else {
            throw failure(.staleGeneration, operation: identity.operation, scope: reference.scope)
        }
        // The reservation identity includes the namespace digest. Reconstruct it from the
        // complete RecoveryResource so this exact reserved-cleanup exception matches the
        // durable fence; a SecretRef alone cannot represent the physical namespace.
        let physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
        try admission.validate(physical, scope: reference.scope, storage: .vault)
        let namespace = try expectedNamespace(for: reference, authorization: authorization)
        let account = try lookupAccount(for: reference, namespace: namespace)
        let receiptID = UUID()
        let protectionAtRead = keychain.protectionEpoch
        let beforeRecord: ScopedVaultKeychainRecord
        switch keychain.copy(account: account, includeSecret: false) {
        case .failure:
            return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                          beforeDigest: "", afterDigest: "", state: .indeterminate,
                                          noPartialRetirement: false)
        case .success(let item):
            guard try metadata(item, account: account, matches: reference, namespace: namespace) else {
                return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                              beforeDigest: Self.hexDigest(item.metadata), afterDigest: "",
                                              state: .indeterminate, noPartialRetirement: false)
            }
            beforeRecord = item
        }
        let beforeDigest = Self.hexDigest(beforeRecord.metadata)
        guard keychain.protectionEpoch == protectionAtRead else {
            return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                          beforeDigest: beforeDigest, afterDigest: "", state: .indeterminate,
                                          noPartialRetirement: false)
        }
        guard leaseByReference[reference.id] == nil else {
            return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                          beforeDigest: beforeDigest, afterDigest: beforeDigest, state: .present,
                                          noPartialRetirement: true)
        }
        guard !Task.isCancelled, !deadline.isExpired(at: clock.now()) else {
            return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                          beforeDigest: beforeDigest, afterDigest: beforeDigest, state: .present,
                                          noPartialRetirement: true)
        }

        var exactRemoveReturned = false
        do {
            let receipt = try remove(reference, command: command, authorization: authorization)
            if case .removed(let removed) = receipt.outcome, removed == reference {
                exactRemoveReturned = true
            }
        } catch {
            // Independent metadata readback below decides whether the target remains intact.
        }

        let afterDigest: String
        let state: ResourceCleanupBackendObservation.TargetState
        let noPartialRetirement: Bool
        if keychain.protectionEpoch != protectionAtRead {
            afterDigest = ""
            state = .indeterminate
            noPartialRetirement = false
        } else {
            switch keychain.copy(account: account, includeSecret: false) {
            case .failure(let status) where status == errSecItemNotFound:
                afterDigest = ""
                if exactRemoveReturned {
                    state = .absent
                    noPartialRetirement = true
                } else {
                    state = .indeterminate
                    noPartialRetirement = false
                }
            case .success(let item):
                afterDigest = Self.hexDigest(item.metadata)
                if try metadata(item, account: account, matches: reference, namespace: namespace) {
                    state = .present
                    noPartialRetirement = true
                } else {
                    state = .indeterminate
                    noPartialRetirement = false
                }
            case .failure:
                afterDigest = ""
                state = .indeterminate
                noPartialRetirement = false
            }
        }
        return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                      beforeDigest: beforeDigest, afterDigest: afterDigest, state: state,
                                      noPartialRetirement: noPartialRetirement)
    }

    /// Reconciles an unresolved attempt without issuing a Keychain mutation. Absence is
    /// deliberately indeterminate because Keychain has no attempt-bound durable tombstone.
    func observeReservedCleanup(
        _ identity: ResourceCleanupIdentity,
        deadline: MonotonicDeadline,
        admission: PrivateStoreResourceAdmission
    ) throws -> ResourceCleanupBackendObservation {
        guard case .vault(let reference, _) = identity.resource.reference else {
            throw failure(.invalidInput, operation: identity.operation,
                          scope: identity.resource.key.partition.scope)
        }
        let authorization = try VaultScope(
            owner: reference.owner,
            operation: identity.operation,
            scope: reference.scope,
            generations: reference.generations,
            allowedActions: [.remove],
            allowedPurposes: [reference.purpose],
            deadline: deadline
        )
        let command = VaultCommand.remove(reference, operation: identity.operation)
        try validate(command, authorization: authorization, at: clock.now())
        let physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
        try admission.validate(physical, scope: reference.scope, storage: .vault)
        let namespace = try expectedNamespace(for: reference, authorization: authorization)
        let account = try lookupAccount(for: reference, namespace: namespace)
        let receiptID = UUID()
        let protectionAtRead = keychain.protectionEpoch
        let beforeDigest: String
        let afterDigest: String
        let state: ResourceCleanupBackendObservation.TargetState
        let noPartialRetirement: Bool
        switch keychain.copy(account: account, includeSecret: false) {
        case .success(let item):
            beforeDigest = Self.hexDigest(item.metadata)
            afterDigest = beforeDigest
            if try metadata(item, account: account, matches: reference, namespace: namespace),
               leaseByReference[reference.id] == nil,
               keychain.protectionEpoch == protectionAtRead {
                state = .present
                noPartialRetirement = true
            } else {
                state = .indeterminate
                noPartialRetirement = false
            }
        case .failure:
            beforeDigest = ""
            afterDigest = ""
            state = .indeterminate
            noPartialRetirement = false
        }
        guard keychain.protectionEpoch == protectionAtRead else {
            return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                          beforeDigest: beforeDigest, afterDigest: "",
                                          state: .indeterminate, noPartialRetirement: false)
        }
        return try cleanupObservation(reference: reference, identity: identity, receiptID: receiptID,
                                      beforeDigest: beforeDigest, afterDigest: afterDigest,
                                      state: state, noPartialRetirement: noPartialRetirement)
    }

    private func cleanupObservation(
        reference: SecretRef,
        identity: ResourceCleanupIdentity,
        receiptID: UUID,
        beforeDigest: String,
        afterDigest: String,
        state: ResourceCleanupBackendObservation.TargetState,
        noPartialRetirement: Bool
    ) throws -> ResourceCleanupBackendObservation {
        let material = ScopedVaultCleanupReadbackMaterial(
            version: 1,
            reference: reference,
            attempt: identity.operation,
            receiptID: receiptID,
            beforeMetadataDigest: beforeDigest,
            afterMetadataDigest: afterDigest,
            targetState: state.rawValue
        )
        let digest = Self.hexDigest(try Self.encode(material))
        return ResourceCleanupBackendObservation(
            identity: identity,
            backendOperation: identity.operation,
            generation: reference.generations,
            receiptID: receiptID,
            backend: .vaultMetadata,
            readbackDigest: digest,
            targetState: state,
            noPartialRetirement: noPartialRetirement
        )
    }

    private static func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func lend(
        _ lease: VaultBorrowLease,
        authorization: VaultScope,
        boundNamespace: VaultNamespaceBinding? = nil,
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
        advanceLeaseEpoch()
        defer { finishLease(lease.id) }

        let namespace = try boundNamespace ?? expectedNamespace(for: lease.reference, authorization: authorization)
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
        admission: PrivateStoreResourceAdmission,
        inputAccessOverride: (any VaultSecretInputAccess)? = nil,
        requireReadback: Bool = false
    ) throws -> VaultReceipt {
        guard let inputAccess = inputAccessOverride ?? self.inputAccess else {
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
                advanceMetadataEpoch()
                switch addResult {
                case .success where !requireReadback:
                    result = .stored(reference)
                    return

                case .success, .duplicate, .uncertain:
                    let status: OSStatus
                    switch addResult {
                    case .duplicate(let value), .uncertain(let value): status = value
                    default: status = errSecSuccess
                    }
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
        authorization: VaultScope,
        boundNamespace: VaultNamespaceBinding? = nil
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
        let namespace = try boundNamespace ?? expectedNamespace(for: reference, authorization: authorization)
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
        advanceLeaseEpoch()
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
        advanceMetadataEpoch()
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

    private static func family(for reference: SecretRef) -> RecoveryResourceFamily? {
        switch (reference.owner, reference.purpose, reference.protectionClass) {
        case (.accounts, .accountCredential, .accountCredential): .accountCredentials
        case (.anisette, .providerState, .providerState): .anisetteState
        case (.identities, .signingKey, .signingKey): .signingKeys
        case (.identities, .identityCertificateMaterial, .identityCertificateMaterial): .identityFiles
        case (.pairing, .pairingCredential, .pairingCredential): .pairingState
        case (.accountTransfer, .accountTransfer, .transferMaterial): .accountTransferState
        case (.backup, .backup, .backupMaterial): .backupState
        default: nil
        }
    }

    private static func validNamespace(_ namespace: VaultNamespaceRecord, for purpose: ProtectedValuePurpose) -> Bool {
        let hasNoOtherValues: Bool
        switch namespace.kind {
        case .none:
            hasNoOtherValues = namespace.providerKey == nil && namespace.signingKeyFingerprint == nil
                && namespace.pairingIdentity == nil && namespace.pairingProtocol == nil
                && namespace.accountTransferID == nil && namespace.backupID == nil
        case .provider:
            hasNoOtherValues = namespace.providerKey != nil && namespace.signingKeyFingerprint == nil
                && namespace.pairingIdentity == nil && namespace.pairingProtocol == nil
                && namespace.accountTransferID == nil && namespace.backupID == nil
        case .signingKeyFingerprint:
            hasNoOtherValues = namespace.providerKey == nil && namespace.signingKeyFingerprint != nil
                && namespace.pairingIdentity == nil && namespace.pairingProtocol == nil
                && namespace.accountTransferID == nil && namespace.backupID == nil
        case .pairing:
            hasNoOtherValues = namespace.providerKey == nil && namespace.signingKeyFingerprint == nil
                && namespace.pairingIdentity != nil && namespace.pairingProtocol.flatMap(PairingProtocol.init(rawValue:)) != nil
                && namespace.accountTransferID == nil && namespace.backupID == nil
        case .accountTransfer:
            hasNoOtherValues = namespace.providerKey == nil && namespace.signingKeyFingerprint == nil
                && namespace.pairingIdentity == nil && namespace.pairingProtocol == nil
                && namespace.accountTransferID != nil && namespace.backupID == nil
        case .backup:
            hasNoOtherValues = namespace.providerKey == nil && namespace.signingKeyFingerprint == nil
                && namespace.pairingIdentity == nil && namespace.pairingProtocol == nil
                && namespace.accountTransferID == nil && namespace.backupID != nil
        }
        guard hasNoOtherValues else { return false }
        switch (purpose, namespace.kind) {
        case (.accountCredential, .none), (.providerState, .provider), (.signingKey, .signingKeyFingerprint),
             (.pairingCredential, .pairing), (.accountTransfer, .accountTransfer), (.backup, .backup):
            return true
        case (.identityCertificateMaterial, .none):
            return true
        default:
            return false
        }
    }

    private static func inventoryIssue(for status: OSStatus) -> RecoveryInventoryIssue {
        switch status {
        case errSecInteractionNotAllowed: .locked
        case errSecAuthFailed, errSecMissingEntitlement, errSecNoAccessForItem, errSecUserCanceled: .accessDenied
        case errSecDecode: .corrupt
        case errSecDataTooLarge: .partial
        case errSecNotAvailable, errSecUnimplemented: .unavailable
        default: .unavailable
        }
    }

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
        case (.identities, .identityCertificateMaterial, .identityCertificateMaterial, nil):
            valid = Self.isIdentityMaterialScope(input.scope, generations: input.generations)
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
        case .identityCertificateMaterial:
            guard authorization.owner == .identities,
                  reference.protectionClass == .identityCertificateMaterial,
                  Self.isIdentityMaterialScope(reference.scope, generations: reference.generations) else {
                throw failure(.userRejected, operation: authorization.operation, scope: authorization.scope, domain: .authorization)
            }
            // M06 binds this opaque reference to the exact CertificateID in its identity row.
            // M17 verifies owner/scope/generations and the opaque item identity; it does not
            // maintain a second certificate registry or infer an identity from vault bytes.
            return nil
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

    /// Builds the same namespace-only digest used by vault recovery inventory for an
    /// owner-verified reference. This exposes no vault bytes and adds no namespace authority.
    static func recoveryNamespaceDigest(for binding: VaultNamespaceBinding) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(Self.digest(of: VaultNamespaceRecord(binding: binding))))
    }

    static func recoveryNamespaceDigestForUnnamespacedReference() throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(Self.digest(of: VaultNamespaceRecord(binding: nil))))
    }

    /// M17 calls under its admission barrier. Prove exact escrow metadata without borrowing
    /// any secret or changing the vault's lease or storage state.
    func verifyBackupCommitment(
        _ resource: RecoveryResource, namespace: VaultNamespaceBinding, deadline: MonotonicDeadline,
        operation: OperationIdentity, admission: PrivateStoreResourceAdmission
    ) throws {
        guard resource.key.partition.family == .backupState || resource.key.partition.family == .accountTransferState else {
            throw failure(.staleGeneration, operation: operation, scope: resource.key.partition.scope)
        }
        try verifyTransferCommitment(resource, namespace: namespace, deadline: deadline, operation: operation, admission: admission)
    }

    func verifyTransferCommitment(
        _ resource: RecoveryResource, namespace: VaultNamespaceBinding?, deadline: MonotonicDeadline,
        operation: OperationIdentity, admission: PrivateStoreResourceAdmission
    ) throws {
        let scope = resource.key.partition.scope
        if Task.isCancelled {
            throw failure(.cancelled, operation: operation, scope: scope, domain: .cancellation, certainty: .cancelled)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, operation: operation, scope: scope)
        }
        guard case .vault(let reference, let digest) = resource.reference,
              Self.validNamespace(VaultNamespaceRecord(binding: namespace), for: reference.purpose),
              digest == (try namespace.map(Self.recoveryNamespaceDigest) ?? Self.recoveryNamespaceDigestForUnnamespacedReference()) else {
            throw failure(.staleGeneration, operation: operation, scope: scope)
        }
        try admission.validate(RecoveryPhysicalResourceIdentity.from(resource), scope: scope, storage: .vault)
        let account = try lookupAccount(for: reference, namespace: namespace)
        switch keychain.copy(account: account, includeSecret: false) {
        case .success(let item):
            guard try metadata(item, account: account, matches: reference, namespace: namespace) else {
                throw failure(.integrityFailure, operation: operation, scope: scope)
            }
        case .failure:
            throw failure(.unavailable, operation: operation, scope: scope)
        }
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
             (.identities, .identityCertificateMaterial, .identityCertificateMaterial),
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

    private static func isIdentityMaterialScope(_ scope: Scope, generations: ContextGenerations) -> Bool {
        scope.deviceID == nil && scope.appID == nil && scope.sourceID == nil
            && generations.session == nil && generations.device == nil && generations.pairing == nil
            && (scope.accountID == nil) == (generations.account == nil)
            && (scope.teamID == nil) == (generations.team == nil)
            && (scope.teamID == nil || scope.accountID != nil)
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
            advanceLeaseEpoch()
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

    private func advanceLeaseEpoch() {
        leaseEpoch = leaseEpoch == UInt64.max ? 0 : leaseEpoch + 1
    }

    private func advanceMetadataEpoch() {
        metadataEpoch = metadataEpoch == UInt64.max ? 0 : metadataEpoch + 1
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

struct ScopedVaultKeychainInventoryItem: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let metadata: Data
    let attributes: ScopedVaultKeychainAttributes

    var description: String { "ScopedVaultKeychainInventoryItem(<redacted>)" }
    var debugDescription: String { description }
}

enum ScopedVaultKeychainInventoryResult: Sendable {
    case page(items: [ScopedVaultKeychainInventoryItem], revision: UInt64, nextAccount: String?)
    case failure(OSStatus)
}

struct ScopedVaultRecoveryMetadataPage: Sendable {
    let entries: [RecoveryStorageEntry]
    let revision: UInt64
    let nextAccount: String?
    let scannedCount: UInt64
    let leaseEpoch: UInt64
    let protectionEpoch: UInt64
    let metadataEpoch: UInt64
    let issue: RecoveryInventoryIssue?
}

struct ScopedVaultRecoveryEpochs: Equatable, Sendable {
    let lease: UInt64
    let protection: UInt64
    let metadata: UInt64
}

private struct ScopedVaultCleanupReadbackMaterial: Codable, Sendable {
    let version: Int
    let reference: SecretRef
    let attempt: OperationIdentity
    let receiptID: UUID
    let beforeMetadataDigest: String
    let afterMetadataDigest: String
    let targetState: String
}

enum ScopedVaultKeychainResult: Sendable {
    case success(ScopedVaultKeychainRecord)
    case failure(OSStatus)
}

protocol ScopedVaultKeychainClient: Sendable {
    var policy: ScopedVaultKeychainPolicy { get }
    var protectionEpoch: UInt64 { get }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult
    func delete(account: String) -> OSStatus
    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult
    @MainActor func launchProtectedDataAvailable() -> Bool
    func launchPresenceStatus() -> OSStatus
}

extension ScopedVaultKeychainClient {
    var protectionEpoch: UInt64 { 0 }

    @MainActor func launchProtectedDataAvailable() -> Bool { true }
    func launchPresenceStatus() -> OSStatus { errSecUnimplemented }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        .failure(errSecUnimplemented)
    }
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
    private let protectionEpochSource = SystemVaultProtectionEpoch.shared

    var protectionEpoch: UInt64 { protectionEpochSource.current() }

    @MainActor func launchProtectedDataAvailable() -> Bool {
        #if canImport(UIKit)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    func launchPresenceStatus() -> OSStatus {
        let query = ScopedVaultKeychainInventoryQuery.noninteractivePresence(policy: policy)
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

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
        let requestedClass = kSecClassGenericPassword as String
        // The exact Security query supplies the class when the attribute dictionary omits it.
        // An explicitly returned class must still agree with the query.
        guard let attributes = result as? [String: Any],
              attributes[kSecClass as String] == nil || attributes[kSecClass as String] as? String == requestedClass,
              let metadata = attributes[kSecAttrGeneric as String] as? Data else {
            return .failure(errSecDecode)
        }
        let secret = attributes[kSecValueData as String] as? Data
        if includeSecret && secret == nil { return .failure(errSecDecode) }
        let returnedAttributes = ScopedVaultKeychainAttributes(
            itemClass: requestedClass,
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

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        // Security.framework provides no stable offset/keyset continuation for this query.
        // Ask for at most one metadata row; if one exists, report partial instead of treating
        // that row as a complete inventory. Injected providers can exercise deterministic paging.
        guard afterAccount == nil, limit == RecoveryInventoryPage<RecoveryStorageEntry>.capacity else {
            return .failure(errSecUnimplemented)
        }
        let query = ScopedVaultKeychainInventoryQuery.attributesOnly(policy: policy)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .page(items: [], revision: 1, nextAccount: nil)
        }
        guard status == errSecSuccess else { return .failure(status) }
        // A successful one-row response proves that this service is nonempty, but cannot prove
        // that the remaining rows were observed. Do not expose a partial sample as a page.
        _ = result
        return .failure(errSecDataTooLarge)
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

enum ScopedVaultKeychainInventoryQuery {
    static func attributesOnly(policy: ScopedVaultKeychainPolicy) -> [String: Any] {
        var query = privateService(policy: policy)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        return query
    }

    static func noninteractivePresence(policy: ScopedVaultKeychainPolicy) -> [String: Any] {
        var query = privateService(policy: policy)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    private static func privateService(policy: ScopedVaultKeychainPolicy) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: policy.serviceIdentifier,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue
        #endif
        return query
    }
}

private final class SystemVaultProtectionEpoch: @unchecked Sendable {
    static let shared = SystemVaultProtectionEpoch()

    private let lock = NSLock()
    private var value: UInt64 = 1
    #if canImport(UIKit)
    private var observers: [NSObjectProtocol] = []
    #endif

    private init() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.advance() })
        observers.append(center.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.advance() })
        #endif
    }

    func current() -> UInt64 { lock.withLock { value } }

    private func advance() {
        lock.withLock {
            if value < UInt64.max { value += 1 }
        }
    }

    deinit {
        #if canImport(UIKit)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        #endif
    }
}
