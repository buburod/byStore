import ByStoreDomain
import Foundation

/// M04's scoped local acquisition. The owning composition resolves the protected execution
/// adapter and current grants. This workflow never opens a package or selects a remote operator.
public actor OnDeviceAnisette {
    public enum Origin: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case protectedImport(approvedOrigin: SHA256Digest)
        case remoteODA(approvedChannel: SHA256Digest)

        public var description: String { "OnDeviceAnisette.Origin(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct NativeProduct: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let abi: UInt32
        public let artifact: SHA256Digest

        public init(abi: UInt32, artifact: SHA256Digest) {
            self.abi = abi
            self.artifact = artifact
        }

        public var description: String { "OnDeviceAnisette.NativeProduct(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The current owner reads back the profile for the exact permitted origin and acts.
    /// The rights digest binds that reviewed profile and its revision. Package trust and
    /// individual image validation remain in the existing protected staging boundary.
    public struct Admission: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: AnisetteRequest
        public let status: ProviderRuntimeStatus
        public let product: NativeProduct
        public let rights: SHA256Digest
        public let origin: Origin
        public let package: ProtectedFileReference
        public let approvedPackageDigest: SHA256Digest
        public let manifestDigest: SHA256Digest
        public let stateID: ProviderStateID

        public init(request: AnisetteRequest, status: ProviderRuntimeStatus, product: NativeProduct,
                    rights: SHA256Digest, origin: Origin, package: ProtectedFileReference,
                    approvedPackageDigest: SHA256Digest, manifestDigest: SHA256Digest, stateID: ProviderStateID) {
            self.request = request
            self.status = status
            self.product = product
            self.rights = rights
            self.origin = origin
            self.package = package
            self.approvedPackageDigest = approvedPackageDigest
            self.manifestDigest = manifestDigest
            self.stateID = stateID
        }

        public var description: String { "OnDeviceAnisette.Admission(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum StateInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case reuse(ProviderStateSnapshot)
        case provision(replacing: ProviderStateSnapshot?)

        public var description: String { "OnDeviceAnisette.StateInput(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Execution: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let admission: Admission
        public let state: ProviderStateSnapshot
        public let headers: AnisetteHeaders

        public init(admission: Admission, state: ProviderStateSnapshot, headers: AnisetteHeaders) {
            self.admission = admission
            self.state = state
            self.headers = headers
        }

        public var description: String { "OnDeviceAnisette.Execution(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Current = @Sendable (AnisetteRequest) async throws -> Admission?
    public typealias ReadState = @Sendable (AnisetteRequest) async throws -> ProviderStateSnapshot?
    /// The adapter performs the protected borrow, final grant check, bounded execution and
    /// drain. Fresh provisioning requires the existing M17 CAS. Throws that cannot prove
    /// disposal must carry the original operation or cleanup resource for reconciliation.
    public typealias Execute = @Sendable (Admission, StateInput) async throws -> Execution
    public typealias Reconcile = @Sendable (Admission, UUID?) async throws -> Void

    private enum Activity {
        case idle
        case acquiring
        case issued(UUID, AnisetteRequest)
        case unresolved(Admission, UUID?)
        case reconciling
    }

    private let scope: ProviderScope
    private let linkedProduct: NativeProduct
    private let clock: any MonotonicClock
    private let current: Current
    private let readState: ReadState
    private let execute: Execute
    private let reconcileOriginal: Reconcile
    private var activity = Activity.idle
    private var lastReleased: (UUID, AnisetteRequest)?
    private var lastReconciled: AnisetteRequest?

    public init(scope: ProviderScope, linkedProduct: NativeProduct, clock: any MonotonicClock,
                current: @escaping Current, readState: @escaping ReadState,
                execute: @escaping Execute, reconcile: @escaping Reconcile) {
        self.scope = scope
        self.linkedProduct = linkedProduct
        self.clock = clock
        self.current = current
        self.readState = readState
        self.execute = execute
        self.reconcileOriginal = reconcile
    }

    public func acquire(_ request: AnisetteRequest, matching expected: ProviderRuntimeStatus) async throws -> AnisetteLease {
        try check(request)
        guard case .idle = activity else { throw failure(.unavailable, request) }
        guard request.operation != lastReleased?.1.operation, request.operation != lastReconciled?.operation,
              expected.scope == scope, expected.selection.providerID == scope.providerID else {
            throw failure(.staleGeneration, request)
        }
        guard expected.selection.mode == .local, expected.isEligible else { throw failure(.unavailable, request) }

        activity = .acquiring
        defer { if case .acquiring = activity { activity = .idle } }

        guard let admission = try await observe(request, using: current) else { throw failure(.unavailable, request) }
        try validate(admission, request: request, expected: expected)
        let prior = try await observe(request, using: readState)
        let input = try stateInput(prior, admission: admission)
        try await revalidate(admission)

        let returned: Execution
        do {
            returned = try await execute(admission, input)
        } catch let cleanup as ProviderCleanupRecoveryFailure {
            activity = .unresolved(admission, cleanup.recoveryResourceID)
            throw ProviderCleanupRecoveryFailure(primaryFailure: bound(cleanup.primaryFailure, request),
                cleanupFailure: bound(cleanup.cleanupFailure, request), recoveryResourceID: cleanup.recoveryResourceID)
        } catch let recovery as ProviderAcquisitionRecoveryFailure {
            let matching = recovery.operationID == request.operation.operationID && recovery.attemptID == request.operation.attemptID
            throw retain(admission, problem: matching ? bound(recovery.primaryFailure, request) : nil)
        } catch let problem as Failure {
            let scoped = bound(problem, request)
            guard scoped.effectCertainty == .unavailable || scoped.effectCertainty == .cancelled,
                  !AnisettePreparationFailure.needsReconciliation(scoped) else {
                throw retain(admission, problem: scoped)
            }
            throw scoped
        } catch {
            throw retain(admission)
        }

        do {
            try check(request)
            guard returned.admission == admission else { throw failure(.staleGeneration, request) }
            try await revalidate(admission)
            guard try await observe(request, using: readState) == returned.state,
                  try stateInput(returned.state, admission: admission) == .reuse(returned.state) else {
                throw failure(.staleGeneration, request)
            }
            switch input {
            case .reuse(let state):
                guard returned.state == state else { throw failure(.staleGeneration, request) }
            case .provision(let replacing):
                let (revision, overflow) = (replacing?.revision.rawValue ?? 0).addingReportingOverflow(1)
                guard !overflow, returned.state.revision.rawValue == revision else {
                    throw failure(.staleGeneration, request)
                }
            }
            try await revalidate(admission)
            let lease = try AnisetteLease(request: request, headers: returned.headers, acquiredAt: clock.now())
            activity = .issued(lease.leaseID, request)
            return lease
        } catch let problem as Failure {
            throw retain(admission, problem: bound(problem, request))
        } catch {
            throw retain(admission)
        }
    }

    public func release(_ lease: AnisetteLease) throws {
        if let (id, request) = lastReleased, matches(lease, id: id, request: request) { return }
        guard case .issued(let id, let request) = activity, matches(lease, id: id, request: request) else {
            throw failure(.staleGeneration, operation: lease.operation)
        }
        lastReleased = (id, request)
        activity = .idle
    }

    public func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        guard case .unresolved(let admission, let resource) = activity, admission.request == request else {
            throw failure(.staleGeneration, request)
        }
        // Revocation and expiry stop acquisition. They do not prevent safe cleanup of the
        // original operation, which the owning port must reconcile without resubmitting it.
        activity = .reconciling
        do {
            try await reconcileOriginal(admission, resource)
            lastReconciled = request
            activity = .idle
        } catch {
            activity = .unresolved(admission, resource)
            if let problem = error as? Failure { throw bound(problem, request) }
            throw failure(.unknownOutcome, request, certainty: .unknown)
        }
    }

    private func matches(_ lease: AnisetteLease, id: UUID, request: AnisetteRequest) -> Bool {
        lease.leaseID == id && lease.operation == request.operation && lease.scope == scope
            && lease.purpose == request.purpose && lease.deadline == request.deadline
    }

    private func observe<Value: Sendable>(
        _ request: AnisetteRequest, using read: @Sendable (AnisetteRequest) async throws -> Value
    ) async throws -> Value {
        try check(request)
        let result: Value
        do {
            result = try await read(request)
        } catch let problem as Failure {
            throw bound(problem, request)
        } catch is CancellationError {
            throw failure(.cancelled, request)
        } catch {
            throw failure(.unavailable, request)
        }
        try check(request)
        return result
    }

    private func validate(_ admission: Admission, request: AnisetteRequest, expected: ProviderRuntimeStatus) throws {
        guard admission.request == request, admission.status == expected,
              admission.package.owner == .anisette, admission.package.operation == request.operation,
              admission.package.scope == (try scope.protectedStorageScope()),
              admission.package.generations == expected.generations else {
            throw failure(.staleGeneration, request)
        }
        guard admission.product == linkedProduct, linkedProduct.abi != 0,
              admission.package.digest == admission.approvedPackageDigest else {
            throw failure(.invalidInput, request)
        }
    }

    private func revalidate(_ admission: Admission) async throws {
        guard try await observe(admission.request, using: current) == admission else {
            throw failure(.staleGeneration, admission.request)
        }
    }

    private func stateInput(_ state: ProviderStateSnapshot?, admission: Admission) throws -> StateInput {
        guard let state else { return .provision(replacing: nil) }
        guard state.scope == scope, state.stateID == admission.stateID,
              state.protectedGenerations == admission.status.generations else {
            throw failure(.staleGeneration, admission.request)
        }
        switch state.provisioningStatus {
        case .unprovisioned:
            guard state.revision.rawValue < UInt64.max else { throw failure(.invalidInput, admission.request) }
            return .provision(replacing: state)
        case .ready:
            guard state.libraryManifestDigest == admission.manifestDigest,
                  state.usableADIReference != nil, state.adiIdentifierReference != nil else {
                throw failure(.invalidInput, admission.request)
            }
            return .reuse(state)
        case .provisioning, .quarantined:
            throw failure(.unavailable, admission.request)
        }
    }

    private func check(_ request: AnisetteRequest) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        try request.validate(currentScope: scope, at: clock.now())
    }

    private func retain(_ admission: Admission, problem: Failure? = nil) -> ProviderAcquisitionRecoveryFailure {
        activity = .unresolved(admission, nil)
        let primary = problem ?? failure(.unknownOutcome, admission.request, certainty: .unknown)
        return ProviderAcquisitionRecoveryFailure(primaryFailure: primary, operation: admission.request.operation)
    }

    private func bound(_ problem: Failure, _ request: AnisetteRequest) -> Failure {
        let storage = try? scope.protectedStorageScope()
        guard problem.operationID == nil || problem.operationID == request.operation.operationID,
              problem.attemptID == nil || problem.attemptID == request.operation.attemptID,
              problem.scope == nil || problem.scope == storage else {
            return failure(.unknownOutcome, request, certainty: .unknown)
        }
        return Failure(classification: problem.classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: storage)
    }

    private func failure(_ code: FailureCode, _ request: AnisetteRequest,
                         certainty: EffectCertainty = .unavailable) -> Failure {
        failure(code, operation: request.operation, certainty: certainty)
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity,
                         certainty: EffectCertainty = .unavailable) -> Failure {
        let cancelled = code == .cancelled
        let recovery = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .authentication,
            code: code, phase: .validating, retry: recovery ? .afterReconciliation : .newAttempt,
            effectCertainty: cancelled && !recovery ? .cancelled : certainty,
            recoveryAction: recovery ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: try? scope.protectedStorageScope())
    }
}
