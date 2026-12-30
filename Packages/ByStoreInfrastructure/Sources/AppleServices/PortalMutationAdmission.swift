import CryptoKit
import Foundation
@_spi(PortalTransport) import ByStoreDomain

/// The selected authenticated observation source supplies the complete dependency and
/// membership facts for one route. An omitted or unqualified fact denies the mutation.
struct PortalMutationObservation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let authority: PortalReadAuthority
    let route: SideSignPortalMutationRoute
    let snapshot: PortalRevisionSnapshot
    let facts: SideSignPortalMutationFacts
    let quota: TeamQuotaEvidence?
    let dependentKeys: Set<PortalResourceKey>
    let naturalKeyAbsent: Bool?
    let requestID: RequestID
    let started: MonotonicInstant
    let completed: MonotonicInstant

    var description: String { "PortalMutationObservation(<redacted>)" }
    var debugDescription: String { description }

    func digest(submission: SideSignPortalMutationRequest, command: PortalCommand) throws -> ByStoreDomain.SHA256Digest {
        let scope = command.scope.scope
        guard route == submission.route, snapshot.scope == command.scope, authority.lease.scope == command.scope,
              started <= completed, dependentKeys.count <= 4_096,
              dependentKeys.allSatisfy({ facts.resources[$0] != nil }),
              Set(snapshot.resources.map(\.key)) == Set(command.resourceKeys) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        let keys = Set(command.resourceKeys)
        let activeKeys = Set(snapshot.resources.compactMap { resource -> PortalResourceKey? in
            if case .present(.unversioned) = resource.state { return resource.key }
            return nil
        })
        let absentKeys = Set(snapshot.resources.compactMap { $0.state == .absent ? $0.key : nil })
        guard keys == activeKeys.union(absentKeys), activeKeys.allSatisfy({ facts.resources[$0] != nil }),
              absentKeys.allSatisfy({ facts.resources[$0] == nil }),
              absentKeys.isEmpty || naturalKeyAbsent == true else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        if route.requiresQuota {
            guard let quota, [.serviceAcknowledged, .independentlyObserved, .cryptographicallyVerified]
                .contains(quota.evidenceLevel), let used = quota.observedValue, let limit = quota.limit else {
                throw PortalTransportFailure.make(.unavailable, scope: scope)
            }
            guard used < limit else { throw PortalTransportFailure.make(.unavailable, scope: scope) }
        }
        let payload = try PortalMutationPriorDigest(observation: self, route: route)
        return try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: JournalStorageCodec.encode(payload))))
    }
}

/// Persist only the digest of these exact transient facts. The owner readout cannot make a
/// missing relationship look like an empty set or a presentation snapshot look current.
private struct PortalMutationPriorDigest: Encodable {
    let program: String
    let route: SideSignPortalMutationRoute
    let configuration: UInt64
    let scope: Scope
    let generations: ContextGenerations
    let naturalKeyAbsent: Bool?
    let resources: [PrivatePortalResourcePayload]
    let present: [AccountTeamResourceKey]
    let absent: [AccountTeamResourceKey]
    let members: [AccountTeamResourceKey]?
    let dependents: [AccountTeamResourceKey]
    let permittedCapabilities: [String]
    let quotaCode: String?
    let quotaUsed: UInt64?
    let quotaLimit: UInt64?

    init(observation: PortalMutationObservation, route: SideSignPortalMutationRoute) throws {
        program = observation.authority.program.rawValue
        self.route = route
        configuration = observation.authority.configuration.rawValue
        scope = observation.snapshot.scope.scope
        generations = observation.snapshot.scope.generations
        naturalKeyAbsent = observation.naturalKeyAbsent
        let facts = observation.facts
        resources = try Self.ordered(facts.resources.keys).map { try PrivatePortalResourcePayload(facts.resources[$0]!) }
        let states = observation.snapshot.resources
        present = Self.ordered(states.filter { $0.state != .absent }.map(\.key)).map(\.identity)
        absent = Self.ordered(states.filter { $0.state == .absent }.map(\.key)).map(\.identity)
        members = facts.appGroupMembership.map { Self.ordered($0).map(\.identity) }
        dependents = Self.ordered(observation.dependentKeys).map(\.identity)
        permittedCapabilities = facts.permittedCapabilities.map(\.rawValue).sorted()
        quotaCode = observation.quota?.code.rawValue
        quotaUsed = observation.quota?.observedValue
        quotaLimit = observation.quota?.limit
    }

    private static func ordered(_ keys: some Sequence<PortalResourceKey>) -> [PortalResourceKey] {
        keys.sorted { ($0.kind.rawValue, $0.resourceID.rawValue) < ($1.kind.rawValue, $1.resourceID.rawValue) }
    }
}

struct PortalMutationDisclosure: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let decision: DecisionRequest
    let command: PortalCommand
    let route: SideSignPortalMutationRoute
    let dependents: Set<PortalResourceKey>
    let program: AppleDeveloperProgram

    var appIdDeletionImpact: ManualAppIdManagement.DeletionImpact? {
        guard route == .deleteAppID else { return nil }
        switch program {
        case .free: return .freeAccountReservation
        case .paid: return .paidAccountRemoval
        case .unknown: return nil
        }
    }

    var requiresDestructiveConsent: Bool { route.requiresDestructiveConsent }
    var description: String { "PortalMutationDisclosure(<redacted>)" }
    var debugDescription: String { description }
}

/// Supplied by the authoritative account owner. Keep its fence held only through
/// the local claim and synchronous request acceptance.
protocol PortalMutationAuthorityFence: Sendable {
    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result
}

struct PortalMutationSubmission: Sendable {
    let requestID: RequestID
    let submit: @Sendable () -> PortalMutationResponse?
}

struct PortalMutationResponse: Sendable {
    let response: @Sendable () async throws -> PortalWireReply
}

/// Exact readback from the selected route. Profile and key evidence comes through
/// the existing M07 and M06 verification boundaries.
struct PortalMutationReadback: Sendable {
    let resources: [PortalResourceResult]
    var membership: Set<PortalResourceKey>? = nil
    var issuedPublicKey: PublicKeyFingerprint? = nil
    var verifiedProfile: ProvisioningProfile? = nil
}

/// No default authorizes any route, prepares a request or confirms an outcome.
/// Composition supplies an authenticated adapter for the exact operation, program and lease.
protocol PortalMutationExchange: Sendable {
    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation
    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer
    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission
    /// Verify the response's exact resource identity and applicable authority against the
    /// selected protocol, including certificate public key or signed profile correspondence.
    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest,
                command: PortalCommand, prior: PortalMutationObservation) async throws -> PortalMutationReadback
}

struct PortalMutationClaim: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let operation: OperationIdentity
    let effectID: EffectID
    let scope: Scope
    let generations: ContextGenerations
    let consentID: DecisionID
    let previousState: ByStoreDomain.SHA256Digest
    let desiredState: ByStoreDomain.SHA256Digest
    let commandDigest: ByStoreDomain.SHA256Digest
    let planRevision: UInt64
    let planDigest: ByStoreDomain.SHA256Digest
    let protectedTargets: [ByStoreDomain.SHA256Digest]
    let route: SideSignPortalMutationRoute
    var registration: PortalRegistrationBinding? = nil
    var normalizedDeviceTarget: ByStoreDomain.SHA256Digest? = nil
    var normalizedAppIDTarget: ByStoreDomain.SHA256Digest? = nil

    var key: String {
        Self.journalKey(scope: scope, effect: effectID)
    }

    static func journalKey(scope: Scope, effect: EffectID) -> String {
        RecoveryRecordCodec.key(kind: .portalMutationDispatch,
            identity: scope.installationID.rawValue.uuidString.lowercased() + ":" + effect.rawValue.uuidString.lowercased())
    }

    static func targetDigest(_ identity: [String], scope: Scope) throws -> ByStoreDomain.SHA256Digest {
        var hash = SHA256()
        hash.update(data: try JournalStorageCodec.encode(scope))
        hash.update(data: try JournalStorageCodec.encode(identity))
        return try ByStoreDomain.SHA256Digest(bytes: Data(hash.finalize()))
    }

    var description: String { "PortalMutationClaim(<redacted>)" }
    var debugDescription: String { description }
}

struct PortalMutationJournalRecord: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Status: String, Codable, Sendable {
        case claimed
        case notDispatched
        case confirmed
        case partial
        case unknown

        var retainsTargets: Bool {
            switch self {
            case .claimed, .partial, .unknown: true
            case .notDispatched, .confirmed: false
            }
        }
    }

    let claim: PortalMutationClaim
    let request: RequestID
    let status: Status
    let results: [PortalMutationJournalResource]
    let revision: UInt64
    let recordedAt: Date

    func validate(scope: Scope, generations: ContextGenerations, operation: OperationIdentity, key: String,
                  rowRevision: UInt64) throws {
        guard claim.scope == scope, claim.generations == generations, claim.operation == operation,
              claim.key == key, claim.planRevision > 0, revision == rowRevision, !claim.protectedTargets.isEmpty,
              claim.protectedTargets.count <= 8_500,
              claim.registration.map({ claim.route == .addDevice && $0.isBound(to: scope) }) ?? true,
              claim.normalizedDeviceTarget.map({ claim.route == .addDevice && claim.protectedTargets.contains($0) }) ?? true,
              claim.normalizedAppIDTarget.map({ claim.route == .addAppID && claim.protectedTargets.contains($0) }) ?? true,
              claim.protectedTargets == Array(Set(claim.protectedTargets)).sorted(by: { $0.hex < $1.hex }),
              recordedAt.timeIntervalSince1970.isFinite, results.count <= 2,
              Set(results.map(\.key)).count == results.count,
              results.allSatisfy({ $0.key.accountTeam.accountID == scope.accountID && $0.key.accountTeam.appleTeamID == scope.teamID }),
              (status == .confirmed || status == .partial) == !results.isEmpty,
              status != .confirmed || results.allSatisfy({ $0.state != .unknown }) else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        for result in results {
            _ = try result.value
            if let created = result.createdResource {
                guard claim.route.assignsResourceID, result.state == .present,
                      created.kind == result.key.kind, created.accountTeam == result.key.accountTeam else {
                    throw PortalTransportFailure.make(.integrityFailure, scope: scope)
                }
            }
        }
    }

    var description: String { "PortalMutationJournalRecord(<redacted>)" }
    var debugDescription: String { description }
}

struct PortalMutationJournalResource: Codable, Sendable {
    enum State: String, Codable, Sendable { case present, absent, unknown }
    let key: AccountTeamResourceKey
    let state: State
    let digest: ByStoreDomain.SHA256Digest?
    let createdResource: AccountTeamResourceKey?

    init(_ result: PortalResourceResult) throws {
        key = result.key.identity
        createdResource = result.createdResource?.identity
        switch result.state {
        case .present(.unversioned, let digest):
            state = .present
            self.digest = digest
        case .present(.server, _):
            throw PortalTransportFailure.make(.integrityFailure)
        case .absent:
            state = .absent
            digest = nil
        case .unknown:
            state = .unknown
            digest = nil
        }
    }

    var value: PortalResourceResult {
        get throws {
            let key = try PortalResourceKey(identity: key)
            let result: PortalResourceState
            switch (state, digest) {
            case (.present, let digest?): result = .present(version: .unversioned, stateDigest: digest)
            case (.absent, nil): result = .absent
            case (.unknown, nil): result = .unknown
            default: throw PortalTransportFailure.make(.integrityFailure)
            }
            return PortalResourceResult(key: key, state: result,
                createdResource: try createdResource.map { try PortalResourceKey(identity: $0) })
        }
    }
}

/// Uses the existing M17 writer. Observer and transport results carry no authority until
/// the exact owner decision and both scoped observations have been validated.
struct ScopedPortalMutationAdmission: Sendable {
    let store: PrivateStore
    let schema: StoreSchema
    let configurationScope: SettingScope
    let exchange: any PortalMutationExchange
    let fence: any PortalMutationAuthorityFence
    let clock: any MonotonicClock
    var wallTime: @Sendable () -> Date = { Date() }

    func history(_ effect: EffectIntent) async throws -> PortalMutationJournalRecord? {
        try await store.readPortalMutation(effect, schema: schema)
    }

    func run(_ command: PortalCommand, effect: EffectIntent, authority: PortalReadAuthority,
             device: SelectedRegistrationDevice? = nil, requiresAcquisition: Bool = false,
             requireCurrent: @escaping @Sendable () async throws -> Void) async throws -> PortalReceipt {
        let scope = command.scope.scope
        try command.validateFrozenBindings(session: authority.lease, effect: effect, at: clock.now())
        let commandDigest = try PortalMutationCommandDigest.make(command)
        let registration = try device.map(PrivateStore.registrationBinding)
        if let existing = try await store.readPortalMutation(effect, schema: schema) {
            guard existing.claim.registration == registration else {
                throw PortalTransportFailure.make(.staleGeneration, scope: scope)
            }
            return try receipt(existing, command: command, effect: effect)
        }

        let original = try await inspect(command, effect: effect, authority: authority)
        let request = try SideSignPortalMutations.request(for: command, effect: effect,
            authority: authority, facts: original.facts, now: clock.now())
        let prior = try original.digest(submission: request, command: command)
        guard prior == command.expectedPriorStateDigest else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        let question = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: effect.operationID,
            attemptID: effect.attemptID, generations: effect.generations, deadline: effect.deadline, choices: [.approve, .reject])
        let answer = try await exchange.consent(PortalMutationDisclosure(decision: question, command: command,
            route: request.route, dependents: original.dependentKeys, program: authority.program))
        try await requireCurrent()
        let decisionContext = DecisionValidationContext(operationID: effect.operationID, attemptID: effect.attemptID,
                                                       generations: effect.generations, consumedRequestIDs: [])
        guard (try? question.validate(answer, in: decisionContext, at: clock.now())) == .approve else {
            throw PortalTransportFailure.make(.userRejected, scope: scope)
        }
        let submission = try await exchange.prepare(request.wire, session: authority.lease)
        guard submission.requestID == request.wire.id else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        let fresh = try await inspect(command, effect: effect, authority: authority)
        guard try fresh.digest(submission: request, command: command) == prior else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        try command.validatePinnedSideSignAdmission(original: original.scan(digest: prior),
            fresh: fresh.scan(digest: prior), session: authority.lease, effect: effect, at: clock.now())
        try await requireCurrent()
        let normalizedDeviceTarget: ByStoreDomain.SHA256Digest?
        if case .registerDevice(_, let identifier, _) = command.mutation {
            normalizedDeviceTarget = try PortalMutationClaim.targetDigest(["device-identifier", identifier.rawValue.lowercased()], scope: scope)
        } else {
            normalizedDeviceTarget = nil
        }
        let normalizedAppIDTarget: ByStoreDomain.SHA256Digest?
        if case .registerAppID(let key, let identifier, _, _) = command.mutation {
            // The namespace belongs to the account/team, even when the caller's scope is narrower.
            let teamScope = try Scope(installationID: scope.installationID, accountID: key.accountTeam.accountID,
                                      teamID: key.accountTeam.appleTeamID)
            normalizedAppIDTarget = try PortalMutationClaim.targetDigest(
                ["bundle-identifier-insensitive", identifier.rawValue.lowercased()], scope: teamScope)
        } else {
            normalizedAppIDTarget = nil
        }
        var targets = try protectedTargets(command, prior: original)
        if let normalizedDeviceTarget { targets.insert(normalizedDeviceTarget) }
        if let normalizedAppIDTarget { targets.insert(normalizedAppIDTarget) }
        let claim = PortalMutationClaim(operation: command.operation, effectID: command.effectID, scope: scope,
            generations: effect.generations, consentID: question.id, previousState: prior, desiredState: command.desiredStateDigest,
            commandDigest: commandDigest, planRevision: effect.planVersion.revision, planDigest: effect.planVersion.digest,
            protectedTargets: targets.sorted { $0.hex < $1.hex },
            route: request.route, registration: registration, normalizedDeviceTarget: normalizedDeviceTarget,
            normalizedAppIDTarget: normalizedAppIDTarget)
        let groupRemoval: PortalResourceKey?
        if case .removeAppGroup(let key) = command.mutation {
            groupRemoval = key
        } else {
            groupRemoval = nil
        }
        let (record, response) = try await fence.withCurrentPortalAuthority(authority.lease) {
            try await store.handoffPortalMutation(claim, session: authority.lease,
                configurationScope: configurationScope, configuration: authority.configuration, deadline: effect.deadline,
                submission: submission, schema: schema, groupRemoval: groupRemoval, requiresAcquisition: requiresAcquisition)
        }
        guard let response else { return try receipt(record, command: command, effect: effect) }

        let (state, results) = await verifiedOutcome(response, submission: request, command: command, original: original)
        do {
            let committed = try await store.recordPortalMutationOutcome(record, status: state, results: results, schema: schema)
            return try receipt(committed, command: command, effect: effect)
        } catch {
            // The durable claim survives failed or uncertain attribution. A claim alone
            // supplies neither a successful result nor permission to send again.
            return try receipt(record, command: command, effect: effect)
        }
    }

    private func inspect(_ command: PortalCommand, effect: EffectIntent, authority: PortalReadAuthority)
    async throws -> PortalMutationObservation {
        try command.validateFrozenBindings(session: authority.lease, effect: effect, at: clock.now())
        let started = clock.now()
        let observed = try await exchange.inspect(command, effect: effect, authority: authority)
        let now = clock.now()
        try command.validateFrozenBindings(session: authority.lease, effect: effect, at: now)
        guard observed.authority == authority, observed.started >= started, observed.completed <= now else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        return observed
    }

    private func protectedTargets(_ command: PortalCommand, prior: PortalMutationObservation) throws
    -> Set<ByStoreDomain.SHA256Digest> {
        var subjects = Set(command.resourceKeys).union(prior.dependentKeys)
        switch command.mutation {
        case .createProfile(_, let spec), .updateProfile(_, let spec):
            subjects.formUnion([spec.appIDKey] + spec.certificateKeys + spec.deviceKeys + spec.appGroupKeys)
        default:
            break
        }
        func digest(_ identity: [String]) throws -> ByStoreDomain.SHA256Digest {
            try PortalMutationClaim.targetDigest(identity, scope: command.scope.scope)
        }
        var keys = Set(try subjects.map { try digest([$0.kind.rawValue, $0.resourceID.rawValue]) })
        for key in subjects {
            switch prior.facts.resources[key] {
            case .device(let device)?:
                keys.insert(try digest(["device-identifier", device.identifier.rawValue]))
                if command.resourceKeys.contains(key) {
                    keys.insert(try digest(["device-identifier", device.identifier.rawValue.lowercased()]))
                }
            case .appID(let app)?: keys.insert(try digest(["bundle-identifier", app.bundleIdentifier.rawValue]))
            case .appGroup(let group)?: keys.insert(try digest(["group-identifier", group.identifier.rawValue]))
            default: break
            }
        }
        switch command.mutation {
        case .registerDevice(_, let id, _):
            keys.insert(try digest(["device-identifier", id.rawValue]))
        case .registerAppID(_, let id, _, _):
            keys.insert(try digest(["bundle-identifier", id.rawValue]))
        case .createAppGroup(_, let id, _):
            keys.insert(try digest(["group-identifier", id.rawValue]))
        case .updateAppGroup(_, let id?, _):
            keys.insert(try digest(["group-identifier", id.rawValue]))
        case .submitCertificateCSR:
            // No second issuance in a team while the first candidate is unresolved.
            keys.insert(try digest(["certificate-issuance"]))
        default:
            break
        }
        return keys
    }

    private func verifiedOutcome(_ transfer: PortalMutationResponse, submission: SideSignPortalMutationRequest,
        command: PortalCommand, original: PortalMutationObservation)
    async -> (PortalMutationJournalRecord.Status, [PortalMutationJournalResource]) {
        do {
            let wire = submission.wire
            let reply = try await transfer.response()
            try SideSignPortalAdapter.validateMutationAcknowledgement(reply, request: wire)
            let verified = try await exchange.verify(reply, submission: submission, command: command, prior: original)
            let results = verified.resources
            let keys = Set(results.map(\.key))
            guard !keys.isEmpty, keys.count == results.count, keys.isSubset(of: Set(command.resourceKeys)) else {
                return (.unknown, [])
            }
            let resources = try results.map(PortalMutationJournalResource.init)
            let qualifyingState: PortalMutationJournalResource.State
            switch command.mutation {
            case .removeDevice, .removeAppID, .removeAppGroup, .removeProfile: qualifyingState = .absent
            default: qualifyingState = .present
            }
            guard resources.allSatisfy({ $0.state == qualifyingState || $0.state == .unknown }),
                  resources.contains(where: { $0.state == qualifyingState }) else {
                return (.unknown, [])
            }
            let cover = keys == Set(command.resourceKeys) && resources.allSatisfy { $0.state != .unknown }
            let complete = cover && validReadback(verified, submission: submission, command: command, prior: original)
            return (complete ? .confirmed : .partial, resources)
        } catch {
            return (.unknown, [])
        }
    }

    private func validReadback(_ readback: PortalMutationReadback, submission: SideSignPortalMutationRequest,
                               command: PortalCommand, prior: PortalMutationObservation) -> Bool {
        if let expected = submission.appGroupMembership, readback.membership != expected { return false }
        switch command.mutation {
        case .registerDevice, .registerAppID, .createAppGroup:
            return readback.resources.allSatisfy { $0.createdResource != nil }
        case .submitCertificateCSR(_, let request):
            return request.expectedPublicKey != nil && readback.issuedPublicKey == request.expectedPublicKey
                && readback.resources.allSatisfy { $0.createdResource != nil }
        case .createProfile(_, let spec):
            return readback.resources.allSatisfy { $0.createdResource != nil }
                && validProfile(readback.verifiedProfile, spec: spec, prior: prior)
        case .updateProfile(_, let spec):
            return validProfile(readback.verifiedProfile, spec: spec, prior: prior)
        default:
            return true
        }
    }

    private func validProfile(_ candidate: ProvisioningProfile?, spec: PortalProfileSpecification,
                              prior: PortalMutationObservation) -> Bool {
        guard let candidate, candidate.signatureTrust == .cryptographicallyVerified,
              candidate.accountTeam == spec.appIDKey.accountTeam,
              candidate.bundlePattern == .exact(spec.bundleIdentifier.value),
              let entitlements = spec.approvedEntitlements, candidate.entitlements == entitlements else { return false }
        let now = wallTime()
        guard candidate.createdAt <= now, now < candidate.expiresAt else { return false }
        let facts = prior.facts.resources
        let certificateIDs = spec.certificateKeys.compactMap { key -> CertificateID? in
            guard case .certificate(let certificate)? = facts[key] else { return nil }
            return certificate.certificateID
        }
        let devices = spec.deviceKeys.compactMap { key -> PortalDeviceIdentifier? in
            guard case .device(let device)? = facts[key], device.status != .disabled else { return nil }
            return device.identifier
        }
        let groups = spec.appGroupKeys.compactMap { key -> PortalGroupIdentifier? in
            guard case .appGroup(let group)? = facts[key] else { return nil }
            return group.identifier
        }
        return certificateIDs.count == spec.certificateKeys.count && Set(certificateIDs) == Set(candidate.certificateIDs)
            && devices.count == spec.deviceKeys.count && Set(devices) == Set(candidate.deviceIdentifiers)
            && groups.count == spec.appGroupKeys.count && Set(groups) == Set(candidate.appGroups.map(\.identifier))
    }

    func receipt(_ record: PortalMutationJournalRecord, command: PortalCommand, effect: EffectIntent)
    throws -> PortalReceipt {
        guard record.claim.operation == command.operation,
              record.claim.commandDigest == (try PortalMutationCommandDigest.make(command)) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        let certainty: EffectCertainty
        switch record.status {
        case .notDispatched:
            throw PortalTransportFailure.make(.unavailable, scope: command.scope.scope)
        case .claimed, .unknown:
            certainty = .unknown
        case .partial:
            certainty = .partial
        case .confirmed:
            certainty = .confirmed
        }

        let evidence = RedactedEvidence(level: certainty == .confirmed ? .independentlyObserved : .claim,
            expectedDigest: command.desiredStateDigest,
            actualDigest: certainty == .confirmed ? command.desiredStateDigest : nil)
        let receipt = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, subjectIDs: effect.subjectIDs, recordedAt: record.recordedAt,
            certainty: certainty, evidence: evidence)
        return try PortalReceipt(command: command, effect: effect, effectReceipt: receipt,
                                 resourceResults: record.results.map { try $0.value })
    }
}

private extension PortalMutationObservation {
    func scan(digest: ByStoreDomain.SHA256Digest) throws -> PortalMutationScan {
        try PortalMutationScan(snapshot: snapshot, digest: digest, requestID: requestID, session: authority.lease,
                               started: started, completed: completed)
    }
}

private enum PortalMutationCommandDigest {
    static func make(_ command: PortalCommand) throws -> ByStoreDomain.SHA256Digest {
        let fields: [String?]
        switch command.mutation {
        case .registerDevice(_, let id, let name):
            fields = ["registerDevice", id.rawValue, name.rawValue]
        case .updateDevice(_, let id, let name):
            fields = ["updateDevice", id?.rawValue, name?.rawValue]
        case .disableDevice:
            fields = ["disableDevice"]
        case .removeDevice:
            fields = ["removeDevice"]
        case .registerAppID(_, let id, let name, let settings):
            fields = ["registerAppID", id.rawValue, name.rawValue] + capabilities(settings)
        case .updateAppID(_, let name, let settings):
            fields = ["updateAppID", name?.rawValue, settings == nil ? nil : "capabilities"] + capabilities(settings ?? [])
        case .removeAppID:
            fields = ["removeAppID"]
        case .createAppGroup(_, let id, let name):
            fields = ["createAppGroup", id.rawValue, name.rawValue]
        case .updateAppGroup(_, let id, let name):
            fields = ["updateAppGroup", id?.rawValue, name?.rawValue]
        case .removeAppGroup:
            fields = ["removeAppGroup"]
        case .associateAppGroup:
            fields = ["associateAppGroup"]
        case .dissociateAppGroup:
            fields = ["dissociateAppGroup"]
        case .submitCertificateCSR(_, let request):
            fields = ["submitCertificateCSR", request.machineName?.rawValue, request.usage.rawValue,
                      request.expectedPublicKey?.digest.hex, Data(SHA256.hash(data: request.bytes)).base64EncodedString()]
        case .revokeCertificate:
            fields = ["revokeCertificate"]
        case .createProfile(_, let spec):
            fields = ["createProfile"] + profileFields(spec)
        case .updateProfile(_, let spec):
            fields = ["updateProfile"] + profileFields(spec)
        case .removeProfile:
            fields = ["removeProfile"]
        }
        let policy: String
        switch command.observedPolicy {
        case .create: policy = "create"
        case .edit: policy = "edit"
        case .relationship: policy = "relationship"
        case .profileGeneration: policy = "profileGeneration"
        case nil: policy = "conditional"
        }
        let subjects = command.resourceKeys.flatMap { [$0.kind.rawValue, $0.resourceID.rawValue] }
        let digest = SHA256.hash(data: try JournalStorageCodec.encode([fields, subjects.map(Optional.some), [policy]]))
        return try ByStoreDomain.SHA256Digest(bytes: Data(digest))
    }

    private static func capabilities(_ values: [PortalCapabilitySetting]) -> [String?] {
        values.sorted { $0.identifier.rawValue < $1.identifier.rawValue }.flatMap {
            [$0.identifier.rawValue, $0.enabled ? "true" : "false"]
        }
    }

    private static func profileFields(_ spec: PortalProfileSpecification) -> [String?] {
        let keys: [String?] = [spec.appIDKey.resourceID.rawValue, spec.bundleIdentifier.rawValue, spec.name?.rawValue]
            + [spec.certificateKeys, spec.deviceKeys, spec.appGroupKeys].flatMap { keys -> [String?] in
                [String(keys.count)] + keys.map(\.resourceID.rawValue).sorted().map(Optional.some)
            }
        guard let entitlements = spec.approvedEntitlements else { return keys + [nil] }
        let entries = entitlements.entries.flatMap { entry -> [String?] in
            switch entry.value {
            case .string(let value): [entry.key, "string", value]
            case .boolean(let value): [entry.key, "boolean", String(value)]
            case .integer(let value): [entry.key, "integer", String(value)]
            case .strings(let list): [entry.key, "strings", String(list.count)] + list.map(Optional.some)
            }
        }
        return keys + [String(entitlements.entries.count)] + entries
    }
}

extension SideSignPortalMutationRoute {
    var issuesCertificate: Bool { self == .issueDevelopmentCertificate || self == .issueDistributionCertificate }
}

extension PortalMutationClaim {
    func validateAcquisition(_ command: PortalCommand, effect: EffectIntent, usage: String) throws {
        let expectedRoute: SideSignPortalMutationRoute = usage == PortalCertificateUsage.development.rawValue
            ? .issueDevelopmentCertificate : .issueDistributionCertificate
        guard route == expectedRoute, operation == command.operation, effectID == effect.effectID,
              scope == effect.scope, generations == effect.generations,
              desiredState == effect.desiredDigest, previousState == effect.priorDigest,
              planRevision == effect.planVersion.revision, planDigest == effect.planVersion.digest,
              commandDigest == (try PortalMutationCommandDigest.make(command)) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: effect.scope)
        }
    }
}

extension PortalMutationJournalRecord {
    func validateAcquisition(_ command: PortalCommand, effect: EffectIntent, usage: String) throws {
        try claim.validateAcquisition(command, effect: effect, usage: usage)
    }
}
