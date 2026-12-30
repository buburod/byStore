import ByStoreDomain
import Foundation

/// M07 local profile selection. Retained CMS and its verification come from the owner.
/// The editor reads and changes one exact target without changing an installed binding.
public struct ManualProfileAssignment: Sendable {
    public enum Subject: Hashable, Sendable, CustomDebugStringConvertible {
        case draft
        case installed(InstalledApplicationRecord)

        public var debugDescription: String { "ManualProfileAssignment.Subject(<redacted>)" }
    }

    public struct Request: Hashable, Sendable, CustomDebugStringConvertible {
        public let plan: BundleAuthorizationPlan
        public let subject: Subject
        public let target: BundleTarget
        public let expectedRevision: StoreRevision
        public let batchID: UUID

        public init(plan: BundleAuthorizationPlan, subject: Subject, target: BundleTarget,
                    expectedRevision: StoreRevision, batchID: UUID) throws {
            guard plan.targets.contains(target), expectedRevision.scope == plan.scope.scope,
                  expectedRevision.generations == plan.scope.generations else {
                throw ManualProfileAssignment.failure(.staleGeneration, plan)
            }
            if case .installed(let installed) = subject {
                guard installed.scope == plan.scope.scope,
                      installed.profileBindings.contains(where: {
                          $0.target == target && $0.device == plan.expectedDevice
                      }) else {
                    throw ManualProfileAssignment.failure(.staleGeneration, plan)
                }
            }
            self.plan = plan
            self.subject = subject
            self.target = target
            self.expectedRevision = expectedRevision
            self.batchID = batchID
        }

        public var debugDescription: String { "ManualProfileAssignment.Request(<redacted>)" }
    }

    public typealias Material = MainAndExtensionProfiles.Material

    public enum Edit: Hashable, Sendable, CustomDebugStringConvertible {
        case assign(Material)
        case remove

        public var debugDescription: String { "ManualProfileAssignment.Edit(<redacted>)" }
    }

    public struct Assignment: Hashable, Sendable, CustomDebugStringConvertible {
        public let subject: Subject
        public let target: BundleTarget
        public let planRevision: ProfilePlanDigest
        public let revision: StoreRevision
        public let material: Material?

        public init(request: Request, revision: StoreRevision, material: Material?) {
            subject = request.subject
            target = request.target
            planRevision = request.plan.planRevision
            self.revision = revision
            self.material = material
        }

        /// A later provision operation must freeze a new plan and authorize this selection.
        public var override: ProfileOverrideReference? {
            material.map {
                ProfileOverrideReference(accountTeam: $0.profile.accountTeam,
                                         targetPath: target.path, profileID: $0.profile.profileID)
            }
        }

        public var debugDescription: String { "ManualProfileAssignment.Assignment(<redacted>)" }
    }

    public enum Result: Sendable, CustomDebugStringConvertible {
        case unchanged(Assignment)
        case committed(Assignment, CommitReceipt)
        case recoveryRequired(Request, Edit, CommitReceipt?, Failure)

        public var debugDescription: String { "ManualProfileAssignment.Result(<redacted>)" }
    }

    public enum ImportResult: Sendable, CustomDebugStringConvertible {
        case retained(Material, CommitReceipt)
        case recoveryRequired(Request, ProfileInput, Material, CommitReceipt?, Failure)

        public var debugDescription: String { "ManualProfileAssignment.ImportResult(<redacted>)" }
    }

    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let requireCurrent: @Sendable (Request) async throws -> Void
    private let read: @Sendable (Request, StoreRevision) async throws -> Assignment
    private let retainedProfile: @Sendable (ProfileID, Request, StoreRevision) async throws -> Material?
    private let write: @Sendable (Request, Edit) async throws -> CommitReceipt

    /// Composition supplies M07's current-generation fence and exact P05 reader/writer.
    /// The writer checks the target, active scope and revision atomically through M17.
    /// A known rolled-back write throws a typed failure; uncertain writes keep the batch
    /// identity and return an unknown receipt. Reading and inspecting never write.
    public init(clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                requireCurrent: @escaping @Sendable (Request) async throws -> Void,
                read: @escaping @Sendable (Request, StoreRevision) async throws -> Assignment,
                retainedProfile: @escaping @Sendable (ProfileID, Request, StoreRevision) async throws -> Material?,
                write: @escaping @Sendable (Request, Edit) async throws -> CommitReceipt) {
        self.clock = clock
        self.wallTime = wallTime
        self.requireCurrent = requireCurrent
        self.read = read
        self.retainedProfile = retainedProfile
        self.write = write
    }

    /// Inspect a bounded page from the local inventory. Choices are exact digests
    /// since the same external profile UUID can describe different CMS revisions.
    public func usableProfiles(_ page: [Material], for request: Request) async throws -> [Material] {
        try check(request)
        guard page.count <= ProfileSet.maximumAssignments,
              Set(page.map(\.profile.profileID)).count == page.count else {
            throw Self.failure(.invalidInput, request.plan)
        }
        try await current(request)
        let now = wallTime()
        return try page.filter { material in
            try matches(material, request: request)
            return try issues(material, for: request, at: now).isEmpty
        }.sorted { $0.profile.profileID.digest.hex < $1.profile.profileID.digest.hex }
    }

    /// Explain why a local choice is unavailable while keeping the result bound to
    /// the editor target. This read carries no authority for a later signing operation.
    public func inspect(_ material: Material, for request: Request) async throws -> TargetProfileValidation {
        try await current(request)
        try matches(material, request: request)
        return try TargetProfileValidation(targetPath: request.target.path, profileID: material.profile.profileID,
                                           issues: issues(material, for: request, at: wallTime()))
    }

    /// Import through the existing M07 contract. Its reader resolves only the opaque
    /// staged reference. Keep an unassigned import separate from explicit assignment.
    public func importRetained(
        _ input: ProfileInput, for request: Request, using provisioning: any ProvisioningPort,
        stagedFile: @Sendable (ProfileInput) async throws -> ProtectedFileReference,
        retain: @Sendable (ProfileCandidate, ProtectedFileReference, Request) async throws -> CommitReceipt
    ) async throws -> ImportResult {
        try check(request)
        guard input.scope == request.plan.scope, input.operation == request.plan.operation,
              input.deadline.instant <= request.plan.deadline.instant else {
            throw Self.failure(.staleGeneration, request.plan)
        }
        try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
        try await current(request)
        try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
        let candidate = try await provisioning.importCandidate(input, target: request.target)
        try await current(request)
        try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
        guard candidate.target == request.target, candidate.scope == input.scope,
              candidate.inputReferenceID == input.referenceID, candidate.operation == input.operation,
              candidate.profileID == input.expectedDigest else {
            throw Self.failure(.integrityFailure, request.plan)
        }
        let file = try await stagedFile(input)
        try await current(request)
        try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
        let material = Material(profile: candidate.profile, file: file)
        try matches(material, request: request)
        guard file.operation == input.operation else { throw Self.failure(.staleGeneration, request.plan) }
        try authorize(material, for: request)
        var commit: CommitReceipt?
        do {
            let receipt = try await retain(candidate, file, request)
            try validate(receipt, for: request)
            commit = receipt
            if case .unknown(let issue) = receipt.disposition {
                return .recoveryRequired(request, input, material, receipt, issue)
            }
            try await current(request)
            try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
            let observed = try await retainedProfile(candidate.profileID, request, request.expectedRevision.successor())
            try await current(request)
            try input.validate(target: request.target, operation: request.plan.operation, at: clock.now())
            guard observed == material else { throw Self.failure(.integrityFailure, request.plan) }
            try authorize(material, for: request)
            return .retained(material, receipt)
        } catch {
            let issue = try reconciliationIssue(error, receipt: commit, plan: request.plan)
            return .recoveryRequired(request, input, material, commit, issue)
        }
    }

    public func apply(_ edit: Edit, to request: Request) async throws -> Result {
        let desired: Material?
        switch edit {
        case .assign(let material): desired = material
        case .remove: desired = nil
        }
        try await current(request)
        let base = try await read(request, request.expectedRevision)
        try await current(request)
        try validate(base, for: request, at: request.expectedRevision)
        if let desired {
            try authorize(desired, for: request)
            let observed = try await retainedProfile(desired.profile.profileID, request, request.expectedRevision)
            try await current(request)
            guard observed == desired else { throw Self.failure(.staleGeneration, request.plan) }
            try authorize(desired, for: request)
        }
        guard desired != base.material else { return .unchanged(base) }

        var commit: CommitReceipt?
        do {
            let receipt = try await write(request, edit)
            try validate(receipt, for: request)
            commit = receipt
            if case .unknown(let issue) = receipt.disposition {
                return .recoveryRequired(request, edit, receipt, issue)
            }
            let successor = try request.expectedRevision.successor()
            try await current(request)
            let observed = try await read(request, successor)
            try await current(request)
            try validate(observed, for: request, at: successor)
            guard observed.material == desired else { throw Self.failure(.integrityFailure, request.plan) }
            if let desired { try authorize(desired, for: request) }
            return .committed(observed, receipt)
        } catch {
            let issue = try reconciliationIssue(error, receipt: commit, plan: request.plan)
            return .recoveryRequired(request, edit, commit, issue)
        }
    }

    private func matches(_ material: Material, request: Request) throws {
        let file = material.file
        guard file.owner == .provisioning, file.scope == request.plan.scope.scope,
              file.generations == request.plan.scope.generations,
              file.digest == material.profile.profileID.digest,
              file.byteCount <= ArchivePolicy.maximumEntryExpandedBytes else {
            throw Self.failure(.integrityFailure, request.plan)
        }
    }

    private func validate(_ observation: Assignment, for request: Request, at revision: StoreRevision) throws {
        guard observation.subject == request.subject, observation.target == request.target,
              observation.planRevision == request.plan.planRevision, observation.revision == revision else {
            throw Self.failure(.staleGeneration, request.plan)
        }
        if let material = observation.material { try matches(material, request: request) }
    }

    private func validate(_ receipt: CommitReceipt, for request: Request) throws {
        guard receipt.batchID == request.batchID, receipt.expectedRevision == request.expectedRevision else {
            throw Self.failure(.integrityFailure, request.plan)
        }
    }

    private func authorize(_ material: Material, for request: Request) throws {
        try matches(material, request: request)
        guard try issues(material, for: request, at: wallTime()).isEmpty else {
            throw Self.failure(.userRejected, request.plan)
        }
    }

    private func issues(_ material: Material, for request: Request, at now: Date) throws -> [ProfileValidationIssue] {
        let plan = request.plan
        // Account/team mismatch is a candidate incompatibility while reading the inventory.
        guard material.profile.accountTeam.accountID == plan.scope.accountID,
              material.profile.accountTeam.appleTeamID == plan.scope.teamID else { return [.wrongOwner] }
        let receipt = try ProvisioningReceipt(operation: plan.operation, scope: plan.scope,
                                              outcome: .noEffect, certainty: .unavailable, recovery: .none)
        let candidate = try ProfileSet(scope: plan.scope, operation: plan.operation, planRevision: plan.planRevision,
            revision: max(1, request.expectedRevision.value),
            assignments: [.init(targetPath: request.target.path, profile: material.profile)], receipt: receipt)
        let validation = try ProfileValidation.evaluate(candidate, against: plan, at: now)
        guard let target = validation.targets.first(where: { $0.targetPath == request.target.path }) else {
            throw Self.failure(.integrityFailure, plan)
        }
        // An editor can replace an old override; no other authorization issue is waived.
        return target.issues.filter { $0 != .overrideMismatch }
    }

    private func check(_ request: Request) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, request.plan) }
        guard !request.plan.deadline.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, request.plan)
        }
    }

    private func current(_ request: Request) async throws {
        try check(request)
        try await requireCurrent(request)
        try check(request)
    }

    private func reconciliationIssue(_ error: any Error, receipt: CommitReceipt?, plan: BundleAuthorizationPlan) throws -> Failure {
        if let failure = error as? Failure {
            if receipt == nil && failure.code != .integrityFailure && failure.effectCertainty == .unavailable {
                throw failure
            }
            return failure
        }
        // An untyped error after invoking the writer does not prove rollback.
        return Self.failure(.unknownOutcome, plan)
    }

    private static func failure(_ code: FailureCode, _ plan: BundleAuthorizationPlan) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled ? .cancellation : .authorization, code: code,
            phase: .profilesPrepared, retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope.scope)
    }
}
