import ByStoreDomain
import Foundation

/// M04's remote acquisition for one provider scope. The owning runtime supplies the live
/// plan after validating the M02 revisions, explicit endpoint consents and execution gates.
public actor AnisetteRemoteAcquisition {
    public struct Plan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let status: ProviderRuntimeStatus
        public let selected: ProviderConfiguration
        /// Already approved routes for this exact provider scope, in the owner's rotation order.
        public let alternatives: [ProviderConfiguration]
        public let rotationDisabled: Bool

        public init(status: ProviderRuntimeStatus, selected: ProviderConfiguration,
                    alternatives: [ProviderConfiguration], rotationDisabled: Bool) {
            self.status = status
            self.selected = selected
            self.alternatives = alternatives
            self.rotationDisabled = rotationDisabled
        }

        public var description: String { "AnisetteRemoteAcquisition.Plan(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Current = @Sendable (AnisetteRequest) async throws -> Plan?
    public typealias ReadHeaders = @Sendable (AnisetteRequest, ProviderConfiguration, ContextGenerations) async throws -> AnisetteHeaders
    /// Prove the original effect and its resources are resolved before returning. This is a
    /// recovery read and cleanup boundary, independent of whether the old grant still permits acquisition.
    public typealias Reconcile = @Sendable (AnisetteRequest, ProviderConfiguration, UUID?) async throws -> Void

    private struct Issued {
        let id: UUID
        let request: AnisetteRequest

        func matches(_ lease: AnisetteLease) -> Bool {
            id == lease.leaseID && request.operation == lease.operation && request.scope == lease.scope
                && request.purpose == lease.purpose && request.deadline == lease.deadline
        }
    }

    private struct Pending {
        let request: AnisetteRequest
        let route: ProviderConfiguration
        let resourceID: UUID?
    }

    private enum Activity {
        case idle, reading, issued(Issued), unresolved(Pending), reconciling
    }

    private let scope: ProviderScope
    private let clock: any MonotonicClock
    private let current: Current
    private let readHeaders: ReadHeaders
    private let reconcileOriginal: Reconcile
    private var activity = Activity.idle
    private var lastReleased: Issued?

    public init(scope: ProviderScope, clock: any MonotonicClock, current: @escaping Current,
                readHeaders: @escaping ReadHeaders, reconcile: @escaping Reconcile) {
        self.scope = scope
        self.clock = clock
        self.current = current
        self.readHeaders = readHeaders
        self.reconcileOriginal = reconcile
    }

    /// The status is the runtime's expected read fence. Only the current owner plan grants
    /// access. A successful response never changes the saved selection.
    public func acquire(_ request: AnisetteRequest, matching expected: ProviderRuntimeStatus) async throws -> AnisetteLease {
        try check(request)
        guard case .idle = activity else { throw failure(.unavailable, request) }
        guard lastReleased?.request != request else { throw failure(.staleGeneration, request) }
        guard expected.scope == scope, expected.selection.providerID == scope.providerID else {
            throw failure(.staleGeneration, request)
        }
        guard expected.selection.mode == .remote, expected.isEligible else { throw failure(.unavailable, request) }

        activity = .reading
        defer { if case .reading = activity { activity = .idle } }
        guard let plan = try await readCurrent(request) else { throw failure(.unavailable, request) }
        guard plan.status == expected else { throw failure(.staleGeneration, request) }
        let routes = try approvedRoutes(plan, request: request)
        var lastFailure: Failure?
        for route in routes {
            try await verify(plan, route: route, request: request)
            let headers: AnisetteHeaders
            do {
                headers = try await readHeaders(request, route, plan.status.generations)
            } catch let cleanup as ProviderCleanupRecoveryFailure {
                activity = .unresolved(Pending(request: request, route: route, resourceID: cleanup.recoveryResourceID))
                throw ProviderCleanupRecoveryFailure(primaryFailure: bound(cleanup.primaryFailure, request),
                    cleanupFailure: bound(cleanup.cleanupFailure, request), recoveryResourceID: cleanup.recoveryResourceID)
            } catch let recovery as ProviderAcquisitionRecoveryFailure {
                activity = .unresolved(Pending(request: request, route: route, resourceID: nil))
                let matches = recovery.operationID == request.operation.operationID && recovery.attemptID == request.operation.attemptID
                let primary = matches ? bound(recovery.primaryFailure, request) : failure(.unknownOutcome, request, certainty: .unknown)
                throw ProviderAcquisitionRecoveryFailure(primaryFailure: primary, operation: request.operation)
            } catch let problem as Failure {
                let scoped = bound(problem, request)
                if AnisettePreparationFailure.needsReconciliation(scoped) {
                    activity = .unresolved(Pending(request: request, route: route, resourceID: nil))
                    throw ProviderAcquisitionRecoveryFailure(primaryFailure: scoped, operation: request.operation)
                }
                guard scoped.domain == .transport, scoped.effectCertainty == .unavailable,
                      scoped.code == .transportFailure || scoped.code == .backendFailure else { throw scoped }
                // Rotate only after a definitive transport failure within the same approved plan.
                try await verify(plan, route: route, request: request)
                lastFailure = scoped
                continue
            } catch {
                activity = .unresolved(Pending(request: request, route: route, resourceID: nil))
                throw ProviderAcquisitionRecoveryFailure(primaryFailure: failure(.unknownOutcome, request, certainty: .unknown),
                                                         operation: request.operation)
            }
            try await verify(plan, route: route, request: request)
            let lease = try AnisetteLease(request: request, headers: headers, acquiredAt: clock.now())
            activity = .issued(Issued(id: lease.leaseID, request: request))
            return lease
        }
        throw lastFailure ?? failure(.unavailable, request)
    }

    public func release(_ lease: AnisetteLease) throws {
        if lastReleased?.matches(lease) == true { return }
        guard case .issued(let issued) = activity, issued.matches(lease) else {
            let code = AnisettePreparationFailure.make(.staleGeneration, phase: .cleaning)
            throw Failure(classification: code.classification, operationID: lease.operation.operationID,
                          attemptID: lease.operation.attemptID, scope: try? lease.scope.protectedStorageScope())
        }
        lastReleased = issued
        activity = .idle
    }

    /// The preparation owner fences new acquisition before asking whether the
    /// current remote session has finished lending headers or reconciling an exchange.
    public var isQuiescent: Bool {
        if case .idle = activity { return true }
        return false
    }

    public func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        guard case .unresolved(let pending) = activity, pending.request == request else {
            throw failure(.staleGeneration, request)
        }
        activity = .reconciling
        do {
            try await reconcileOriginal(request, pending.route, pending.resourceID)
            activity = .idle
        } catch {
            activity = .unresolved(pending)
            if let problem = error as? Failure { throw bound(problem, request) }
            throw failure(.unknownOutcome, request, certainty: .unknown)
        }
    }

    private func approvedRoutes(_ plan: Plan, request: AnisetteRequest) throws -> [ProviderConfiguration] {
        let selected = try ProviderRegistryEndpoint(plan.selected.endpoint.url.absoluteString)
        let global = try Scope(installationID: scope.installationID)
        guard plan.status.registryID?.scope == global, plan.status.endpointDigest == selected.digest else {
            throw failure(.staleGeneration, request)
        }
        guard plan.alternatives.count < ProviderRegistrySnapshot.maximumEntries else { throw failure(.invalidInput, request) }
        let routes = plan.rotationDisabled ? [plan.selected] : [plan.selected] + plan.alternatives
        var endpoints: Set<ProviderRegistryEndpoint> = []
        var consents: Set<DecisionID> = []
        for route in routes {
            guard route.scope == scope else { throw failure(.staleGeneration, request) }
            guard route.mode == .remote else { throw failure(.unavailable, request) }
            let endpoint = try ProviderRegistryEndpoint(route.endpoint.url.absoluteString)
            guard endpoint.canonicalASCII == route.endpoint.url.absoluteString,
                  case .approved(let consent) = route.consent,
                  endpoints.insert(endpoint).inserted, consents.insert(consent).inserted else {
                throw failure(.invalidInput, request)
            }
        }
        return routes
    }

    private func verify(_ expected: Plan, route: ProviderConfiguration, request: AnisetteRequest) async throws {
        guard try await readCurrent(request) == expected else { throw failure(.staleGeneration, request) }
        try route.validate(currentScope: scope, at: clock.now())
    }

    private func readCurrent(_ request: AnisetteRequest) async throws -> Plan? {
        try check(request)
        let value: Plan?
        do {
            value = try await current(request)
        } catch let problem as Failure {
            throw bound(problem, request)
        } catch is CancellationError {
            throw failure(.cancelled, request)
        } catch {
            throw failure(.unavailable, request)
        }
        try check(request)
        return value
    }

    private func check(_ request: AnisetteRequest) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        try request.validate(currentScope: scope, at: clock.now())
    }

    private func bound(_ problem: Failure, _ request: AnisetteRequest) -> Failure {
        let classification = problem.classification
        // At this boundary a cancelled read either left no lease or remains unresolved.
        let scoped = classification.code == .cancelled && classification.effectCertainty == .cancelled
            ? FailureClassification(domain: classification.domain, code: classification.code, phase: classification.phase,
                retry: classification.retry, effectCertainty: .unavailable, recoveryAction: classification.recoveryAction)
            : classification
        return Failure(classification: scoped, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: try? request.scope.protectedStorageScope())
    }

    private func failure(_ code: FailureCode, _ request: AnisetteRequest,
                         certainty: EffectCertainty = .unavailable) -> Failure {
        bound(AnisettePreparationFailure.make(code, phase: .acquiring, certainty: certainty), request)
    }
}
