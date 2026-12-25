import ByStoreDomain
import Foundation

/// A current owner observation. The peer may be a pending target; this carries no live trust.
struct PairingImportTarget: Equatable, Sendable {
    let scope: Scope
    let generations: ContextGenerations
    let peer: PairingPeerBinding
    let selectionRevision: UInt64
}

enum PairingImportFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext? = nil,
                     phase: FailurePhase = .validating) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        let uncertain = code == .unknownOutcome
        return Failure(classification: FailureClassification(
            domain: cancelled ? .cancellation : (uncertain ? .persistence : .device), code: code, phase: phase,
            retry: uncertain ? .afterReconciliation : (cancelled ? .newAttempt : .never),
            effectCertainty: uncertain ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: uncertain ? .reconcileEffect : (cancelled ? .startNewAttempt : .none)),
            operationID: context?.operation.operationID, attemptID: context?.operation.attemptID, scope: context?.scope)
    }
}

/// Wraps the existing M17 input adapter. This holds one temporary namespace admission and
/// lends the original bytes only to the same vault that stores other protected values.
final class PairingVaultInputAdmission: VaultSecretInputAccess, @unchecked Sendable {
    struct Grant: Equatable, Sendable {
        let request: PairingInput
        let peer: PairingPeerBinding
        let identity: PairingRecordIdentity
        let authorization: VaultScope
    }

    private struct Slot: Sendable {
        let grant: Grant
        var claimed = false
        var validated = false
    }

    private let source: any VaultSecretInputAccess
    private let clock: any MonotonicClock
    // Synchronous access is serialized by the lock. The vault callback never escapes.
    private let lock = NSLock()
    private var slot: Slot?

    init(source: any VaultSecretInputAccess, clock: any MonotonicClock) {
        self.source = source
        self.clock = clock
    }

    func admit(_ grant: Grant) throws {
        try lock.withLock {
            guard slot == nil else { throw PairingImportFailure.make(.unavailable, grant.request.context) }
            slot = Slot(grant: grant)
        }
    }

    func validated(_ grant: Grant) -> Bool {
        lock.withLock { slot?.grant == grant && slot?.validated == true }
    }

    func finish(_ grant: Grant) {
        lock.withLock {
            if slot?.grant == grant { slot = nil }
        }
    }

    func withSecretInput(
        _ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        guard input.purpose == .pairingCredential else {
            try source.withSecretInput(input, authorization: authorization, at: now, using: body)
            return
        }
        let grant = try lock.withLock {
            guard let item = slot, !item.claimed, item.grant.request.input == input,
                  item.grant.authorization == authorization else {
                throw PairingImportFailure.make(.userRejected)
            }
            slot?.claimed = true
            return item.grant
        }
        let context = grant.request.context
        try grant.request.validate(expectedDevice: grant.peer.deviceID,
            currentScope: authorization.scope, currentGenerations: authorization.generations, at: now)
        let namespace = VaultNamespaceBinding.pairing(identity: grant.identity, protocolKind: grant.peer.protocolKind)
        var failure: (any Error)?
        var accepted = false
        do {
            try source.withSecretInput(input, authorization: authorization, at: now) { bytes, binding in
                guard !accepted else {
                    failure = PairingImportFailure.make(.invariantViolation, context)
                    return
                }
                accepted = true
                do {
                    guard binding.issuer == input.issuer, binding.namespace.map({ $0 == namespace }) ?? true,
                          let address = bytes.baseAddress, bytes.count <= ScopedVault.maximumSecretBytes else {
                        throw PairingImportFailure.make(.invalidInput, context)
                    }
                    let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: address), count: bytes.count, deallocator: .none)
                    do {
                        let record = try PairingFileFormat(bytes: data)
                        guard record.inspection.digest == grant.request.claimedDigest else {
                            throw PairingImportFailure.make(.integrityFailure, context)
                        }
                        try record.validate(for: grant.peer)
                    } catch let error as Failure {
                        // This parser has no operation context. Attribute its local rejection
                        // here, before the protected writer can submit any work.
                        throw Failure(classification: error.classification, operationID: context.operation.operationID,
                                      attemptID: context.operation.attemptID, scope: context.scope, backendCode: error.backendCode)
                    }
                    try grant.request.validate(expectedDevice: grant.peer.deviceID, currentScope: authorization.scope,
                        currentGenerations: authorization.generations, at: clock.now())
                    try lock.withLock {
                        guard slot?.grant == grant, slot?.claimed == true else {
                            throw PairingImportFailure.make(.staleGeneration, context)
                        }
                        slot?.validated = true
                    }
                    try body(bytes, VaultInputBinding(issuer: binding.issuer, namespace: namespace))
                } catch {
                    // A failed import also consumes the copied file slot. Report the primary result
                    // after the source has disposed of its locally owned input.
                    failure = error
                }
            }
        } catch {
            throw failure ?? error
        }
        if let failure { throw failure }
        guard accepted else { throw PairingImportFailure.make(.invariantViolation, context) }
    }
}

/// M10 performs local admission and saves through the V17 repository. Session verification
/// remains the independent promotion path. The file adapter and M02 never write owner rows.
actor DevicePairingRecordImporter {
    private let repository: DeviceConnectivityRepository
    private let vault: ScopedVault
    private let inputs: PairingVaultInputAdmission
    private let currentTarget: @Sendable (DeviceRequestContext) async throws -> PairingImportTarget
    private let clock: any MonotonicClock
    private var importing = false

    init(repository: DeviceConnectivityRepository, vault: ScopedVault, inputs: PairingVaultInputAdmission,
         clock: any MonotonicClock,
         currentTarget: @escaping @Sendable (DeviceRequestContext) async throws -> PairingImportTarget) {
        self.repository = repository
        self.vault = vault
        self.inputs = inputs
        self.clock = clock
        self.currentTarget = currentTarget
    }

    func importRecord(_ input: PairingInput, expected: DeviceID) async throws -> PairingRecordRef {
        let context = input.context
        try input.validate(expectedDevice: expected, currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard input.formatVersion == PairingFileFormat.version,
              context.scope.isDeviceOwnerScope(installation: context.scope.installationID),
              context.generations.isDeviceOwnerGeneration else {
            throw PairingImportFailure.make(.invalidInput, context)
        }
        guard !importing else { throw PairingImportFailure.make(.unavailable, context) }
        importing = true
        defer { importing = false }

        let target = try await validateTarget(input, expected: expected)
        let snapshot = try await repository.read(scope: target.scope, generations: target.generations)
        let identity = PairingRecordIdentity(recordID: PairingRecordID(rawValue: context.operation.attemptID.rawValue),
                                             contentDigest: input.claimedDigest)
        guard !snapshot.history.forgotten else { throw PairingImportFailure.make(.staleGeneration, context) }
        guard !snapshot.rows.contains(where: {
            $0.operation == context.operation || $0.pairing?.identity.recordID == identity.recordID
        }) else { throw PairingImportFailure.make(.duplicateIdentity, context) }
        let retained = snapshot.rows.compactMap(\.pairing)
            .filter { $0.peer.protocolKind == input.protocolKind }.map(\.revision).max() ?? 0
        let retired = snapshot.history.retirements.filter { $0.protocolName == input.protocolKind.rawValue }
            .map(\.pairingRevision).max() ?? 0
        let (revision, overflow) = max(retained, retired).addingReportingOverflow(1)
        guard !overflow, snapshot.rows.count < PrivateStore.maximumConfigurationRows else {
            throw PairingImportFailure.make(.unavailable, context)
        }
        guard try await validateTarget(input, expected: expected) == target else {
            throw PairingImportFailure.make(.staleGeneration, context)
        }

        let authorization = try VaultScope(owner: .pairing, operation: context.operation, scope: target.scope,
            generations: target.generations, allowedActions: [.store], allowedPurposes: [.pairingCredential],
            deadline: context.deadline)
        let grant = PairingVaultInputAdmission.Grant(request: input, peer: target.peer, identity: identity,
                                                     authorization: authorization)
        try inputs.admit(grant)
        defer { inputs.finish(grant) }
        let stored = try await vault.vault(.store(input.input, protectionClass: .pairingCredential),
                                           authorization: authorization)
        let credential: SecretRef
        switch stored.outcome {
        case .stored(let reference) where inputs.validated(grant): credential = reference
        default: throw PairingImportFailure.make(.unknownOutcome, context, phase: .committing)
        }

        // If interrupted here, M17 retains the encrypted item and its exact namespace for
        // recovery inventory. There is no speculative deletion or priority over prior records.
        guard try await validateTarget(input, expected: expected) == target else {
            throw PairingImportFailure.make(.staleGeneration, context)
        }
        let candidate = try PairingRecordRef(identity: identity, peer: target.peer, revision: revision,
            formatVersion: input.formatVersion, credential: credential, scope: target.scope,
            generations: target.generations, status: .unverified)
        let receipt = try await repository.commit(.stage(candidate), context: context, expected: snapshot.writeRevision,
                                                  expectedSelectionRevision: target.selectionRevision)
        guard receipt.ownerCommit != nil, receipt.intent.operation == context.operation,
              receipt.intent.deviceLifecycle?.kind == .stagePairing else {
            throw PairingImportFailure.make(.unknownOutcome, context, phase: .committing)
        }
        return candidate
    }

    private func validateTarget(_ input: PairingInput, expected: DeviceID) async throws -> PairingImportTarget {
        let context = input.context
        try input.validate(expectedDevice: expected, currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let target: PairingImportTarget
        do {
            target = try await currentTarget(context)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw PairingImportFailure.make(error is CancellationError ? .cancelled : .unavailable, context)
        }
        try input.validate(expectedDevice: expected, currentScope: target.scope, currentGenerations: target.generations, at: clock.now())
        guard target.peer.deviceID == expected, target.peer.protocolKind == input.protocolKind else {
            throw PairingImportFailure.make(.staleGeneration, context)
        }
        return target
    }
}
