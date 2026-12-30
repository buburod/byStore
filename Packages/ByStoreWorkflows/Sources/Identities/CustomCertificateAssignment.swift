import ByStoreDomain
import Foundation

/// M06 derives explicit custom signer choices for one operation. Durable inventory
/// records identify candidates. Current protected-key observations establish eligibility.
public struct CustomCertificateAssignment: Sendable {
    public struct Request: Hashable, Sendable, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let context: FrozenContext
        public let policy: IdentityPolicy
        public let deadline: MonotonicDeadline
        public let provisioningSession: SessionLease?
        public let inventory: IdentityInventoryRequest

        public init(operation: OperationIdentity, context: FrozenContext, policy: IdentityPolicy,
                    deadline: MonotonicDeadline, provisioningSession: SessionLease? = nil) throws {
            let scope = context.scope
            let generations = context.generations
            guard operation.operationID == context.operationID,
                  scope.accountID != nil, scope.teamID != nil,
                  generations.account != nil, generations.team != nil else {
                throw CustomCertificateAssignment.failure(.staleGeneration, operation, scope)
            }
            switch (policy.use, provisioningSession) {
            case (.appleService, let session?):
                let expected = try AccountTeamScope(scope: scope, generations: generations)
                guard session.scope == expected, session.purpose == .provisioning,
                      deadline.instant <= session.deadline.instant else {
                    throw CustomCertificateAssignment.failure(.staleGeneration, operation, scope)
                }
            case (.localSigning, nil): break
            default: throw CustomCertificateAssignment.failure(.invalidInput, operation, scope)
            }
            self.operation = operation
            self.context = context
            self.policy = policy
            self.deadline = deadline
            self.provisioningSession = provisioningSession
            inventory = try IdentityInventoryRequest(scope: Scope(installationID: scope.installationID,
                accountID: scope.accountID, teamID: scope.teamID),
                generations: .init(account: generations.account, team: generations.team))
        }

        public var debugDescription: String { "CustomCertificateAssignment.Request(<redacted>)" }
    }

    /// Produced by the current M06 protected-material reader. No signing key or
    /// Keychain reference leaves M06 when a candidate is inspected.
    public struct Observation: Hashable, Sendable, CustomDebugStringConvertible {
        public let reference: IdentityReference
        public let report: IdentityReport
        public let statusEvidence: CertificateStatusEvidence?

        public init(reference: IdentityReference, report: IdentityReport, statusEvidence: CertificateStatusEvidence? = nil) {
            self.reference = reference
            self.report = report
            self.statusEvidence = statusEvidence
        }

        public var debugDescription: String { "CustomCertificateAssignment.Observation(<redacted>)" }
    }

    public struct Candidate: Hashable, Sendable, CustomDebugStringConvertible {
        public let reference: IdentityReference
        public let selection: IdentitySelection
        public let currentReport: IdentityReport
        fileprivate let request: Request

        public var debugDescription: String { "CustomCertificateAssignment.Candidate(<redacted>)" }
    }

    public enum Choice: Sendable, CustomDebugStringConvertible {
        case eligible(Candidate)
        case unavailable(IdentityReference, Failure)

        public var debugDescription: String { "CustomCertificateAssignment.Choice(<redacted>)" }
    }

    public struct Page: Sendable, CustomDebugStringConvertible {
        public let source: IdentityInventoryPage
        public let choices: [Choice]

        public var debugDescription: String { "CustomCertificateAssignment.Page(<redacted>)" }
    }

    public struct Assignment: Sendable, CustomDebugStringConvertible {
        public let candidate: Candidate
        public let context: FrozenContext
        public let operation: OperationIdentity
        public let profileRevision: UInt64
        public let bindings: [SigningProfileBinding]

        public var debugDescription: String { "CustomCertificateAssignment.Assignment(<redacted>)" }
    }

    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let requireCurrent: @Sendable (Request) async throws -> Void
    private let enumerate: @Sendable (IdentityInventoryRequest) async throws -> IdentityInventoryPage
    private let inspect: @Sendable (IdentityReference) async throws -> IdentityReport
    private let observe: @Sendable (IdentityReference, Request) async throws -> Observation

    /// Composition supplies exact M06 inventory and live-evidence readers. The live reader
    /// owns the scoped protected-key checks and cleanup.
    public init(clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                requireCurrent: @escaping @Sendable (Request) async throws -> Void,
                enumerate: @escaping @Sendable (IdentityInventoryRequest) async throws -> IdentityInventoryPage,
                inspect: @escaping @Sendable (IdentityReference) async throws -> IdentityReport,
                observe: @escaping @Sendable (IdentityReference, Request) async throws -> Observation) {
        self.clock = clock
        self.wallTime = wallTime
        self.requireCurrent = requireCurrent
        self.enumerate = enumerate
        self.inspect = inspect
        self.observe = observe
    }

    public func choices(for request: Request, after cursor: IdentityInventoryCursor? = nil) async throws -> Page {
        let query = try IdentityInventoryRequest(scope: request.inventory.scope,
            generations: request.inventory.generations, after: cursor)
        let page = try await read(request) { try await enumerate(query) }
        guard page.request == query else { throw failure(.staleGeneration, request) }
        if case .incomplete = page.end { return Page(source: page, choices: []) }
        var choices: [Choice] = []
        choices.reserveCapacity(page.entries.count)
        for reference in page.entries {
            do {
                choices.append(.eligible(try await candidate(reference, for: request)))
            } catch let problem as Failure where problem.code == .userRejected || problem.code == .unavailable {
                choices.append(.unavailable(reference, problem))
            }
        }
        try await current(request)
        return Page(source: page, choices: choices)
    }

    /// A later plan may use this exact selection and report. The result grants no
    /// signing lease, export policy, or permission to substitute a different identity.
    public func candidate(_ reference: IdentityReference, for request: Request) async throws -> Candidate {
        try check(request)
        guard reference.scope == request.inventory.scope,
              reference.generations == request.inventory.generations else {
            throw failure(.staleGeneration, request)
        }
        let startedAt = wallTime()
        let live = try await read(request) { try await observe(reference, request) }
        try validate(live.report, reference: reference, request: request)
        // Check the exact durable reference after the protected observation, when its
        // inventory membership and identity revision can be compared with the live report.
        let persisted = try await read(request) { try await inspect(reference) }
        try validate(persisted, reference: reference, request: request)
        guard live.reference == reference,
              live.statusEvidence.map({ $0.identity == reference }) ?? true,
              live.report.signingKey == persisted.signingKey,
              live.report.keyOwner == persisted.keyOwner,
              live.report.observedAt >= startedAt else {
            throw failure(.staleGeneration, request)
        }
        let selection = try IdentitySelection(identityID: reference.identityID, signingKey: live.report.signingKey,
            keyOwner: live.report.keyOwner, keyGenerations: reference.generations, policy: request.policy)
        try selection.validate(context: request.context)
        do {
            try live.report.validate(selection: selection, policy: request.policy, at: wallTime(),
                                     statusEvidence: live.statusEvidence)
        } catch {
            try check(request)
            throw failure(.userRejected, request)
        }
        return Candidate(reference: reference, selection: selection, currentReport: live.report, request: request)
    }

    /// Freeze the explicit signer against the confirmed P05 map. The final signing
    /// operation still obtains its scoped lease from M06 under the same plan.
    public func assign(
        _ selected: Candidate, to plan: BundleAuthorizationPlan, prepared: MainAndExtensionProfiles.Prepared
    ) async throws -> Assignment {
        let request = selected.request
        try check(request)
        let profiles = prepared.profiles
        guard plan.operation == request.operation, plan.scope.scope == request.context.scope,
              plan.scope.generations == request.context.generations,
              request.context.planDigests.profile.map({ $0 == plan.planRevision }) ?? true,
              plan.identity == selected.selection, plan.identityReport.revision == selected.reference.identityRevision,
              profiles.isCompleteEffect, prepared.commit.certainty == .confirmed,
              prepared.commit.resultingRevision?.value == profiles.revision,
              profiles.assignments.map(\.targetPath) == plan.targets.map(\.path) else {
            throw failure(.staleGeneration, request)
        }
        let current = try await candidate(selected.reference, for: request)
        guard current.selection == selected.selection else { throw failure(.staleGeneration, request) }
        guard !plan.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, request) }
        guard try ProfileValidation.evaluate(profiles, against: plan, at: wallTime()).isAuthorized else {
            throw failure(.userRejected, request)
        }
        let bindings = try profiles.assignments.map { entry in
            guard let file = prepared.file(for: entry.targetPath),
                  file.digest == entry.profile.profileID.digest, file.owner == .provisioning,
                  file.scope == plan.scope.scope, file.generations == plan.scope.generations else {
                throw failure(.integrityFailure, request)
            }
            return SigningProfileBinding(targetPath: entry.targetPath, profileID: entry.profile.profileID)
        }
        let context = request.context
        let bound = try FrozenContext(operationID: context.operationID, scope: context.scope,
            configurationRevision: context.configurationRevision, generations: context.generations,
            deadline: context.deadline, interactionPolicy: context.interactionPolicy,
            planDigests: .init(artifact: context.planDigests.artifact, profile: plan.planRevision,
                               identity: context.planDigests.identity),
            backgroundTriggerID: context.backgroundTriggerID)
        return Assignment(candidate: current, context: bound, operation: request.operation,
                          profileRevision: profiles.revision, bindings: bindings)
    }

    private func validate(_ report: IdentityReport, reference: IdentityReference, request: Request) throws {
        guard report.identityID == reference.identityID, report.revision == reference.identityRevision,
              report.scope == reference.scope, report.generations == reference.generations else {
            throw failure(.staleGeneration, request)
        }
    }

    private func read<Value>(_ request: Request, _ body: () async throws -> Value) async throws -> Value {
        do {
            try await current(request)
            let value = try await body()
            try await current(request)
            return value
        } catch let problem as Failure {
            guard problem.operationID.map({ $0 == request.operation.operationID }) ?? true,
                  problem.attemptID.map({ $0 == request.operation.attemptID }) ?? true,
                  problem.scope.map({ $0 == request.inventory.scope || $0 == request.context.scope }) ?? true else {
                throw failure(.staleGeneration, request)
            }
            throw Failure(classification: problem.classification, operationID: request.operation.operationID,
                          attemptID: request.operation.attemptID, scope: request.context.scope)
        } catch {
            throw failure(error is CancellationError ? .cancelled : .persistenceFailure, request)
        }
    }

    private func current(_ request: Request) async throws {
        try check(request)
        try await requireCurrent(request)
        try check(request)
    }

    private func check(_ request: Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !request.context.isExpired(at: wallTime()), !request.deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, request)
        }
        if let session = request.provisioningSession {
            try session.validate(scope: session.scope, purpose: .provisioning, at: clock.now())
        }
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        Self.failure(code, request.operation, request.context.scope)
    }

    private static func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .authorization, code: code,
            phase: .identityResolved, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
