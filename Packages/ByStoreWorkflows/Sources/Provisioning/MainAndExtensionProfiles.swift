@_spi(PortalTransport) import ByStoreDomain
import CryptoKit
import Foundation

/// M07 prepares one exact profile map. M05 admits Portal effects and M17
/// owns protected files and the atomic publication of their assignments.
public struct MainAndExtensionProfiles: Sendable {
    public enum Targets: Sendable, CustomDebugStringConvertible {
        case customized(AppExtensionResolution, stage: StageLease)
        case installed(InstalledApplicationRecord)

        public var debugDescription: String { "MainAndExtensionProfiles.Targets(<redacted>)" }
    }

    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let plan: ProvisionPlan
        public let operation: OperationPlan
        public let targets: Targets
        public let expectedRevision: StoreRevision
        public let batchID: UUID

        public init(plan: ProvisionPlan, operation: OperationPlan, targets: Targets,
                    expectedRevision: StoreRevision, batchID: UUID) {
            self.plan = plan
            self.operation = operation
            self.targets = targets
            self.expectedRevision = expectedRevision
            self.batchID = batchID
        }

        public var description: String { "MainAndExtensionProfiles.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Prepared by the existing M05 admission path for an exact new or renewed profile.
    public struct Generation: Sendable, CustomDebugStringConvertible {
        public let target: BundleRelativePath
        public let command: PortalCommand
        public let effect: EffectIntent

        public init(target: BundleRelativePath, command: PortalCommand, effect: EffectIntent) {
            self.target = target
            self.command = command
            self.effect = effect
        }

        public var debugDescription: String { "MainAndExtensionProfiles.Generation(<redacted>)" }
    }

    public enum MaterialSource: Sendable, CustomDebugStringConvertible {
        case retained(ProfileID)
        case issued(PortalResourceKey, ProfileID, receipt: PortalReceipt)

        fileprivate var profileID: ProfileID {
            switch self {
            case .retained(let id), .issued(_, let id, _): id
            }
        }

        public var debugDescription: String { "MainAndExtensionProfiles.MaterialSource(<redacted>)" }
    }

    /// Output of the owning protected-material reader. A matching digest is required
    /// on the verified CMS metadata and on the original M17 protected incarnation.
    public struct Material: Hashable, Sendable, CustomDebugStringConvertible {
        public let profile: ProvisioningProfile
        public let file: ProtectedFileReference

        public init(profile: ProvisioningProfile, file: ProtectedFileReference) {
            self.profile = profile
            self.file = file
        }

        public var debugDescription: String { "MainAndExtensionProfiles.Material(<redacted>)" }
    }

    public struct Prepared: Sendable, CustomDebugStringConvertible {
        public let profiles: ProfileSet
        public let commit: CommitReceipt
        private let protectedFiles: [ProfileID: ProtectedFileReference]

        fileprivate init(profiles: ProfileSet, commit: CommitReceipt, materials: [ProfileID: Material]) {
            self.profiles = profiles
            self.commit = commit
            protectedFiles = materials.mapValues(\.file)
        }

        /// A borrower still needs the applicable owner lease for this file.
        public func file(for target: BundleRelativePath) -> ProtectedFileReference? {
            profiles.profile(for: target).flatMap { protectedFiles[$0.profileID] }
        }

        public var debugDescription: String { "MainAndExtensionProfiles.Prepared(<redacted>)" }
    }

    public struct Recovery: Sendable, CustomDebugStringConvertible {
        public let request: Request
        public let attempted: [Generation]
        public let receipts: [PortalReceipt]
        public let protectedFiles: [ProtectedFileReference]
        public let draft: ProfileSet?
        public let commit: CommitReceipt?
        public let failure: Failure

        public var debugDescription: String { "MainAndExtensionProfiles.Recovery(<redacted>)" }
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case prepared(Prepared)
        case recoveryRequired(Recovery)

        public var description: String { "MainAndExtensionProfiles.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let requireCurrent: @Sendable (Request, SessionLease) async throws -> Void
    private let read: @Sendable (MaterialSource, BundleTarget, Request, SessionLease) async throws -> Material?
    private let save: @Sendable (ProfileSet, BundleAuthorizationPlan, [ProtectedFileReference], UUID, StoreRevision) async throws -> CommitReceipt
    private let readDraft: @Sendable (Request, UInt64) async throws -> ProfileSet?

    /// Composition supplies the current owner fence, the protected CMS reader, and
    /// ProvisioningRepository's save and exact-file-bound historical readback.
    public init(
        portal: any PortalPort, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
        requireCurrent: @escaping @Sendable (Request, SessionLease) async throws -> Void,
        read: @escaping @Sendable (MaterialSource, BundleTarget, Request, SessionLease) async throws -> Material?,
        save: @escaping @Sendable (ProfileSet, BundleAuthorizationPlan, [ProtectedFileReference], UUID, StoreRevision) async throws -> CommitReceipt,
        readDraft: @escaping @Sendable (Request, UInt64) async throws -> ProfileSet?
    ) {
        self.portal = portal
        self.clock = clock
        self.wallTime = wallTime
        self.requireCurrent = requireCurrent
        self.read = read
        self.save = save
        self.readDraft = readDraft
    }

    /// M07 freezes the caller's exact retained choices or validated overrides. A missing
    /// selection requires normal M05 acquisition rather than a different retained profile.
    public static func plan(_ request: ProvisionRequest, revision: ProfilePlanDigest,
                            retained: [BundleRelativePath: ProfileID], session: SessionLease,
                            at now: MonotonicInstant, wallTime: Date) throws -> ProvisionPlan {
        try request.validate(session: session, at: now, wallClockNow: wallTime)
        let paths = Set(request.targetGraph.map(\.path))
        let overrides = Dictionary(uniqueKeysWithValues: request.profileOverrides.map { ($0.targetPath, $0.profileID) })
        guard request.context.planDigests.profile == revision, Set(retained.keys).isSubset(of: paths),
              Set(retained.keys).isDisjoint(with: overrides.keys) else {
            throw Failure(classification: .init(domain: .authorization, code: .staleGeneration,
                phase: .validating, retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.scope.scope)
        }
        let sources = request.targetGraph.map { target in
            let source = overrides[target.path].map(ProfileSource.exactOverride)
                ?? retained[target.path].map(ProfileSource.exactReusableProfile) ?? .acquireNew
            return ProfilePlanEntry(targetPath: target.path, source: source)
        }
        return try ProvisionPlan(authorization: BundleAuthorizationPlan(request: request, planRevision: revision),
                                 profileSources: sources)
    }

    public func acquire(
        _ request: Request, session: SessionLease, generation: [Generation] = [],
        mutationSession: SessionLease? = nil, readSession: SessionLease? = nil
    ) async throws -> Result {
        let plan = request.plan.authorization
        let successor = try request.expectedRevision.successor()
        let input = try inputs(request, session: session, generation: generation,
                               mutationSession: mutationSession, readSession: readSession)
        var materials: [ProfileID: Material] = [:]
        var assignments: [BundleProfileAssignment] = []
        var attempted: [Generation] = []
        var receipts: [PortalReceipt] = []
        var retained = Set<ProtectedFileReference>()
        var draft: ProfileSet?
        var commit: CommitReceipt?
        func files() -> [ProtectedFileReference] {
            materials.values.map(\.file).sorted { $0.digest.hex < $1.digest.hex }
        }

        do {
            try await current(request, session)
            for target in input.targets {
                guard let id = input.exact[target.path] else { continue }
                try await current(request, session)
                guard let material = try await read(.retained(id), target, request, session) else {
                    throw failure(.unavailable, request)
                }
                try accept(material, expected: id, request: request)
                retained.insert(material.file)
                try check(request, session)
                try record(material, for: target, in: &materials, assignments: &assignments, request: request)
            }
            if !input.reuseMain && !assignments.isEmpty && !input.commands.isEmpty {
                // Refuse a bad retained selection before the first Portal mutation.
                try validate(assignments, revision: successor.value, request: request, receipts: [], attempted: [], complete: false)
            }

            for target in input.targets {
                guard let dispatch = input.commands[target.path] else { continue }
                guard let mutationSession, let readSession else { throw failure(.invalidInput, request) }
                try await current(request, session)
                try check(request, mutationSession, purpose: .portalMutation)
                try check(request, readSession, purpose: .portalRead)
                attempted.append(dispatch)
                let receipt = try await portal.mutate(dispatch.command, session: mutationSession, effect: dispatch.effect)
                guard receipt == (try PortalReceipt(command: dispatch.command, effect: dispatch.effect,
                    effectReceipt: receipt.effectReceipt, resourceResults: receipt.resourceResults)) else {
                    throw failure(.integrityFailure, request)
                }
                receipts.append(receipt)
                guard receipt.certainty == .confirmed else {
                    throw failure(receipt.certainty == .partial ? .partialEffect : .unknownOutcome, request)
                }
                let source = try issuedSource(dispatch, receipt: receipt, request: request)
                try await current(request, session)
                try check(request, readSession, purpose: .portalRead)
                guard let material = try await read(source, target, request, readSession) else {
                    throw failure(.unavailable, request)
                }
                try accept(material, expected: source.profileID, request: request)
                retained.insert(material.file)
                try check(request, readSession, purpose: .portalRead)
                try record(material, for: target, in: &materials, assignments: &assignments, request: request)
            }

            if input.reuseMain, let main = assignments.first {
                assignments = plan.targets.map { .init(targetPath: $0.path, profile: main.profile) }
            }
            try await current(request, session)
            let candidate = try validate(assignments, revision: successor.value, request: request,
                                         receipts: receipts, attempted: attempted)
            draft = candidate
            let receipt = try await save(candidate, plan, files(), request.batchID, request.expectedRevision)
            guard receipt.batchID == request.batchID, receipt.expectedRevision == request.expectedRevision else {
                throw failure(.integrityFailure, request)
            }
            commit = receipt
            if case .unknown(let issue) = receipt.disposition { throw issue }
            guard receipt.resultingRevision == successor else { throw failure(.integrityFailure, request) }

            try await current(request, session)
            let observed = try await readDraft(request, successor.value)
            try await current(request, session)
            guard observed == candidate else { throw failure(.integrityFailure, request) }
            guard try ProfileValidation.evaluate(candidate, against: plan, at: wallTime()).isAuthorized else {
                throw failure(.userRejected, request)
            }
            let published = try confirmed(candidate, request: request)
            return .prepared(.init(profiles: published, commit: receipt, materials: materials))
        } catch {
            let code: FailureCode = error is CancellationError ? .cancelled : (draft == nil ? .unavailable : .persistenceFailure)
            let issue = error as? Failure ?? failure(code, request)
            guard !attempted.isEmpty || !retained.isEmpty || draft != nil else { throw issue }
            // M05 and M17 keep the original attempt and file holds. This path
            // never repeats a submission or removes a possibly committed file.
            return .recoveryRequired(.init(request: request, attempted: attempted, receipts: receipts,
                protectedFiles: retained.sorted { $0.digest.hex < $1.digest.hex },
                draft: draft, commit: commit, failure: issue))
        }
    }

    private func inputs(
        _ request: Request, session: SessionLease, generation: [Generation],
        mutationSession: SessionLease?, readSession: SessionLease?
    ) throws -> (targets: [BundleTarget], reuseMain: Bool, exact: [BundleRelativePath: ProfileID],
                 commands: [BundleRelativePath: Generation]) {
        let plan = request.plan.authorization
        let operation = request.operation
        guard operation.context.scope == plan.scope.scope, operation.context.generations == plan.scope.generations,
              operation.operationID == plan.operation.operationID, operation.parentOperationID == plan.operation.parentOperationID,
              plan.operation.requestID.map({ $0 == operation.requestID }) ?? true,
              plan.deadline.instant <= operation.deadline.instant, operation.context.planDigests.profile == plan.planRevision,
              request.expectedRevision.scope == plan.scope.scope, request.expectedRevision.generations == plan.scope.generations,
              let main = plan.targets.first(where: { $0.kind == .application }) else {
            throw failure(.staleGeneration, request)
        }
        try check(request, session)
        let reuse: Bool
        switch request.targets {
        case .customized(let resolution, let stage):
            try stage.validate(operation: plan.operation, context: operation.context, at: clock.now())
            guard operation.kind != .profileRefresh, plan.deadline.instant <= stage.deadline.instant,
                  resolution.customization.operation == plan.operation,
                  resolution.customization.sourceManifestID == stage.manifestID,
                  Set(resolution.provisioningTargets) == Set(plan.targets.map(\.path)) else {
                throw failure(.staleGeneration, request)
            }
            reuse = resolution.profileStrategy == .requestCompatibleMainProfile
        case .installed(let installed):
            let bindings = installed.profileBindings
            guard operation.kind == .profileRefresh, installed.scope == plan.scope.scope,
                  main.path == installed.mainBundlePath, main.effectiveBundleID == installed.key.effectiveBundleID,
                  installed.signer == .init(identityID: plan.identity.identityID, signingKey: plan.identity.signingKey),
                  Set(plan.targets.map(\.path)) == Set([installed.mainBundlePath] + installed.extensions.map(\.path)),
                  Set(bindings.map(\.target)) == Set(plan.targets),
                  bindings.allSatisfy({ $0.device == plan.expectedDevice && $0.certificateID == plan.identity.signingKey.certificateID
                      && $0.identity.identityID == plan.identity.identityID && $0.identity.signingKey == plan.identity.signingKey }) else {
                throw failure(.staleGeneration, request)
            }
            reuse = false
        }
        let targets = reuse ? [main] : [main] + plan.targets.filter { $0.path != main.path }
        let activePaths = Set(targets.map(\.path))
        var exact: [BundleRelativePath: ProfileID] = [:]
        var expected = Set<BundleRelativePath>()
        for entry in request.plan.profileSources {
            let override = plan.profileOverrides.first { $0.targetPath == entry.targetPath }
            switch entry.source {
            case .exactOverride(let id):
                guard override?.profileID == id else { throw failure(.staleGeneration, request) }
                exact[entry.targetPath] = id
            case .exactReusableProfile(let id):
                guard override == nil else { throw failure(.invalidInput, request) }
                exact[entry.targetPath] = id
            case .acquireNew:
                guard override == nil else { throw failure(.invalidInput, request) }
                if activePaths.contains(entry.targetPath) { expected.insert(entry.targetPath) }
            }
        }
        if reuse, let id = exact[main.path], !exact.values.allSatisfy({ $0 == id }) {
            throw failure(.userRejected, request)
        }
        guard generation.count == expected.count, Set(generation.map(\.target)) == expected,
              Set(generation.map(\.effect.effectID)).count == generation.count,
              Set(generation.flatMap(\.command.resourceKeys)).count == generation.count else {
            throw failure(.invalidInput, request)
        }
        if !generation.isEmpty {
            guard let mutationSession, let readSession, mutationSession.reference == session.reference,
                  readSession.reference == session.reference else { throw failure(.staleGeneration, request) }
            try check(request, readSession, purpose: .portalRead)
            // Use the canonical receipt's bound and attempt validation before any dispatch.
            _ = try ProvisioningReceipt(operation: plan.operation, scope: plan.scope, outcome: .unknown,
                certainty: .unknown, recovery: .retainLastGoodAndReconcile, intents: generation.map(\.effect))
            for item in generation {
                guard let target = targets.first(where: { $0.path == item.target }) else {
                    throw failure(.invalidInput, request)
                }
                try verify(item, for: target, request: request, session: mutationSession)
            }
        }
        return (targets, reuse, exact, Dictionary(uniqueKeysWithValues: generation.map { ($0.target, $0) }))
    }

    private func verify(_ item: Generation, for target: BundleTarget, request: Request, session: SessionLease) throws {
        let plan = request.plan.authorization
        let command = item.command
        let spec: PortalProfileSpecification
        switch command.mutation {
        case .createProfile(_, let value), .updateProfile(_, let value): spec = value
        default: throw failure(.invalidInput, request)
        }
        func resources(_ kind: PortalResourceKind) -> [PortalResource] {
            plan.portalSnapshots.first { $0.kind == kind }?.resources ?? []
        }
        let keys = Set(spec.appGroupKeys)
        let groups = resources(.appGroup).compactMap { resource -> PortalGroupIdentifier? in
            guard case .appGroup(let group) = resource, keys.contains(group.key) else { return nil }
            return group.identifier
        }
        guard command.observedPolicy == .profileGeneration, command.operation == plan.operation, command.scope == plan.scope,
              item.effect.planVersion == request.operation.version, item.effect.deadline.instant <= plan.deadline.instant,
              spec.bundleIdentifier.value == target.effectiveBundleID, spec.approvedEntitlements == target.entitlements,
              resources(.appID).contains(where: {
                  guard case .appID(let app) = $0 else { return false }
                  return app.key == spec.appIDKey && app.bundleIdentifier == spec.bundleIdentifier
              }),
              resources(.certificate).contains(where: {
                  guard case .certificate(let certificate) = $0 else { return false }
                  return spec.certificateKeys.contains(certificate.key)
                      && certificate.certificateID == plan.identity.signingKey.certificateID
                      && certificate.status != .revoked && certificate.status != .expired
              }),
              resources(.device).contains(where: {
                  guard case .device(let device) = $0 else { return false }
                  return spec.deviceKeys.contains(device.key) && device.identifier == plan.expectedDevice && device.status == .enabled
              }),
              groups.count == keys.count, Set(groups) == Set(target.appGroups.map(\.identifier)) else {
            throw failure(.staleGeneration, request)
        }
        if case .updateProfile(let key, _) = command.mutation {
            guard resources(.profile).contains(where: {
                guard case .profile(let existing) = $0 else { return false }
                return existing.key == key && existing.bundleIdentifier == spec.bundleIdentifier
            }) else { throw failure(.staleGeneration, request) }
        }
        try command.validateFrozenBindings(session: session, effect: item.effect, at: clock.now())
    }

    private func issuedSource(_ item: Generation, receipt: PortalReceipt, request: Request) throws -> MaterialSource {
        guard receipt.effectReceipt.evidence.level == .independentlyObserved
                || receipt.effectReceipt.evidence.level == .cryptographicallyVerified,
              receipt.resourceResults.count == 1, let result = receipt.resourceResults.first,
              case .present(_, let digest) = result.state else { throw failure(.integrityFailure, request) }
        let key: PortalResourceKey
        if case .createProfile = item.command.mutation {
            guard let created = result.createdResource else { throw failure(.integrityFailure, request) }
            key = created
        } else {
            key = result.key
        }
        return .issued(key, ProfileID(digest: digest), receipt: receipt)
    }

    private func accept(_ material: Material, expected: ProfileID, request: Request) throws {
        let plan = request.plan.authorization
        guard material.profile.profileID == expected, material.file.digest == expected.digest,
              material.file.owner == .provisioning, material.file.revision == 2,
              material.file.scope == plan.scope.scope, material.file.generations == plan.scope.generations else {
            throw failure(.integrityFailure, request)
        }
    }

    private func record(
        _ material: Material, for target: BundleTarget, in materials: inout [ProfileID: Material],
        assignments: inout [BundleProfileAssignment], request: Request
    ) throws {
        let id = material.profile.profileID
        if let prior = materials[id], prior != material { throw failure(.conflictingIdentity, request) }
        materials[id] = material
        assignments.append(.init(targetPath: target.path, profile: material.profile))
    }

    @discardableResult
    private func validate(
        _ assignments: [BundleProfileAssignment], revision: UInt64, request: Request,
        receipts: [PortalReceipt], attempted: [Generation], complete: Bool = true
    ) throws -> ProfileSet {
        let plan = request.plan.authorization
        let evidence = receipts.map(\.effectReceipt)
        let observations = evidence.map {
            Observation(id: .init($0.effectID.rawValue), operationID: $0.operationID, effectID: $0.effectID,
                scope: $0.scope, generations: $0.generations, serviceGeneration: $0.serviceGeneration,
                subjectIDs: $0.subjectIDs, observedAt: $0.recordedAt, evidence: $0.evidence)
        }
        let receipt = try ProvisioningReceipt(operation: plan.operation, scope: plan.scope,
            outcome: evidence.isEmpty ? .noEffect : .confirmed, certainty: evidence.isEmpty ? .unavailable : .confirmed,
            recovery: .none, intents: attempted.map(\.effect), effects: evidence, observations: observations)
        let profiles = try ProfileSet(scope: plan.scope, operation: plan.operation, planRevision: plan.planRevision,
                                      revision: revision, assignments: assignments, receipt: receipt)
        let result = try ProfileValidation.evaluate(profiles, against: plan, at: wallTime())
        let checked = result.targets.filter { complete || $0.profileID != nil }
        guard checked.allSatisfy(\.isAuthorized) else {
            throw failure(checked.contains { $0.issues.contains(.missingProfile) } ? .unavailable : .userRejected, request)
        }
        let selected = request.plan.profileSources.allSatisfy { entry in
            switch entry.source {
            case .exactOverride(let id), .exactReusableProfile(let id):
                let actual = profiles.profile(for: entry.targetPath)
                return actual.map { $0.profileID == id } ?? !complete
            case .acquireNew:
                return true
            }
        }
        guard selected else { throw failure(.userRejected, request) }
        return profiles
    }

    private func confirmed(_ candidate: ProfileSet, request: Request) throws -> ProfileSet {
        guard candidate.receipt.outcome == .noEffect else { return candidate }
        // The owner commit and its readback are the effect for an entirely retained map.
        // This records a P05 assignment, with no Portal or device acknowledgement.
        let plan = request.plan.authorization
        let scope = plan.scope
        let digestFields = [plan.planRevision.digest.hex, String(candidate.revision)] + candidate.assignments.flatMap {
            [$0.targetPath.rawValue, $0.profile.profileID.digest.hex, $0.profile.profileUUID.uuidString]
        }
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: JSONEncoder().encode(digestFields))))
        let profiles = Set(candidate.assignments.map(\.profile.profileID)).sorted { $0.digest.hex < $1.digest.hex }
        let subjects = profiles.map(EvidenceSubjectID.profile)
        let intent = EffectIntent(operationID: plan.operation.operationID, effectID: .init(request.batchID),
            attemptID: plan.operation.attemptID, planVersion: request.operation.version, kind: .profileMutation,
            scope: scope.scope, generations: scope.generations, subjectIDs: subjects, desiredDigest: digest,
            deadline: plan.deadline, requiresObservation: true)
        let evidence = RedactedEvidence(level: .independentlyObserved, expectedDigest: digest, actualDigest: digest)
        let now = wallTime()
        let effect = EffectReceipt(operationID: intent.operationID, effectID: intent.effectID, scope: scope.scope,
            generations: scope.generations, subjectIDs: subjects, recordedAt: now, certainty: .confirmed, evidence: evidence)
        let observation = Observation(id: .init(request.batchID), operationID: intent.operationID, effectID: intent.effectID,
            scope: scope.scope, generations: scope.generations, subjectIDs: subjects, observedAt: now, evidence: evidence)
        let receipt = try ProvisioningReceipt(operation: plan.operation, scope: scope, outcome: .confirmed,
            certainty: .confirmed, recovery: .none, intents: [intent], effects: [effect], observations: [observation])
        return try ProfileSet(scope: scope, operation: plan.operation, planRevision: plan.planRevision,
                              revision: candidate.revision, assignments: candidate.assignments, receipt: receipt)
    }

    private func current(_ request: Request, _ session: SessionLease) async throws {
        try check(request, session)
        try await requireCurrent(request, session)
        try check(request, session)
    }

    private func check(_ request: Request, _ session: SessionLease, purpose: ApplePurpose = .provisioning) throws {
        let plan = request.plan.authorization
        let now = clock.now()
        let date = wallTime()
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !plan.deadline.isExpired(at: now), !request.operation.context.isExpired(at: date) else {
            throw failure(.deadlineExceeded, request)
        }
        guard plan.deadline.instant <= session.deadline.instant else { throw failure(.invalidInput, request) }
        try session.validate(scope: plan.scope, purpose: purpose, at: now)
        try plan.identity.validate(context: request.operation.context)
        try plan.identityReport.validate(selection: plan.identity, policy: plan.identity.policy, at: date)
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        let plan = request.plan.authorization
        let certainty: EffectCertainty = code == .partialEffect ? .partial : (code == .unknownOutcome ? .unknown : .unavailable)
        let reconcile = certainty == .partial || certainty == .unknown
        return Failure(classification: .init(domain: code == .cancelled ? .cancellation : .authorization, code: code,
            phase: .profilesPrepared, retry: reconcile ? .afterReconciliation : .never,
            effectCertainty: code == .cancelled ? .cancelled : certainty, recoveryAction: reconcile ? .reconcileEffect : .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope.scope)
    }
}
