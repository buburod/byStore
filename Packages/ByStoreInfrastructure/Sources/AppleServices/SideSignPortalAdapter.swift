import CryptoKit
import Foundation
import Security
@_spi(PortalTransport) @_spi(BoundedInput) @_spi(PrivateStore) import ByStoreDomain

/// The authenticated exchange is supplied by the session owner. The scoped adapter has no
/// credential resolver, endpoint override, URLSession or production transport composition.
protocol PortalScopedTransport: Sendable {
    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply
    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation
}

struct PortalWireRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: RequestID
    let url: URL
    let methodOverride: String?
    let contentType: String
    let body: Data
    let deadline: MonotonicDeadline
    var method: String { "POST" }
    var maximumResponseBytes: Int { PrivateStore.maximumBatchBytes }
    var description: String { "PortalWireRequest(<redacted>)" }
    var debugDescription: String { description }
}

struct PortalWireReply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let requestID: RequestID
    let url: URL
    let status: Int
    let body: Data
    /// The authenticated transport must account for continuations. An incomplete list is never
    /// converted to an empty or final page.
    let complete: Bool
    var description: String { "PortalWireReply(<redacted>)" }
    var debugDescription: String { description }
}

struct PortalReadAuthority: Equatable, Sendable {
    let lease: SessionLease
    let configuration: ConfigurationRevision
    let program: AppleDeveloperProgram

    func certificateRoute() throws -> PortalCertificateListRoute {
        switch program {
        case .paid: return .developerPortal
        case .free: return .developerServices2
        case .unknown: throw PortalTransportFailure.make(.unavailable, scope: lease.scope.scope)
        }
    }
}

enum PortalTransportFailure {
    static func make(_ code: FailureCode, scope: Scope? = nil, retry: RetryDisposition = .never) -> Failure {
        Failure(classification: FailureClassification(
            domain: .transport, code: code, phase: .acquiring, retry: retry,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: retry == .safeRead ? .retrySafeRead : .none
        ), scope: scope)
    }
}

/// Read halves recognize only facts present in the pinned response families. The injected status
/// and acknowledgement profile is scoped evidence from the selected transport. Controlled
/// fixtures supply it here. No default admits any certificate status or a deletion response.
struct PortalCertificateResponseProfile: Sendable {
    let statuses: [String: PortalCertificateStatus]
    let outcome: @Sendable (PortalWireRequest, PortalWireReply) -> PortalCertificateOutcome
    let route: PortalCertificateListRoute

    init(route: PortalCertificateListRoute = .developerPortal, statuses: [String: PortalCertificateStatus],
         outcome: @escaping @Sendable (PortalWireRequest, PortalWireReply) -> PortalCertificateOutcome) {
        self.route = route
        self.statuses = statuses
        self.outcome = outcome
    }
}

/// The M05 owner delivers an assembled adapter and its exact mutation writer to M01.
@_spi(PortalComposition)
public struct ApplicationPortalTransport: Sendable {
    public let port: any PortalPort
    private let admission: ScopedPortalMutationAdmission?

    fileprivate init(port: SideSignPortalAdapter, admission: ScopedPortalMutationAdmission?) {
        self.port = port
        self.admission = admission
    }

    public func admitsMutation(in store: PrivateStore, schema: StoreSchema) -> Bool {
        guard let admission else { return false }
        return admission.store === store && admission.schema == schema
    }
}

actor SideSignPortalAdapter: DeviceRegistrationPortal, ManualProfilePortal, CertificateAcquisitionPortal {
    nonisolated var applicationTransport: ApplicationPortalTransport {
        ApplicationPortalTransport(port: self, admission: mutationAdmission)
    }

    private struct Collection: Sendable {
        let authority: PortalReadAuthority
        let revision: PortalSnapshotRevision
        let fetchedAt: Date
        let resources: [PortalResource]
        let appIdExpirations: [PortalResourceKey: Date]
    }

    private struct Listing: Sendable {
        let resources: [PortalResource]
        let appIdExpirations: [PortalResourceKey: Date]
        let certificateRows: [PortalCertificateListRow]
        let issuedCertificateDER: Data?
        let digest: ByStoreDomain.SHA256Digest
        let requestID: RequestID
        let startedAt: MonotonicInstant
        let completedAt: MonotonicInstant
        let fetchedAt: Date
    }

    private let transport: any PortalScopedTransport
    private let readAuthority: @Sendable (SessionLease) async throws -> PortalReadAuthority
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let recordID: @Sendable (PortalResourceKey) async throws -> PortalAppIDRecordID
    private let responseProfile: PortalCertificateResponseProfile?
    private let enabledDeviceStatus: @Sendable (String, AppleDeveloperProgram) -> Bool
    private let mutationAdmission: ScopedPortalMutationAdmission?
    private var collections: [PortalResourceKind: Collection] = [:]
    private struct ListTicket: Equatable {
        let scope: AccountTeamScope
        let id = UUID()
    }

    private var started: [PortalResourceKind: ListTicket] = [:]
    private var revision: UInt64 = 0

    init(
        transport: any PortalScopedTransport,
        readAuthority: @escaping @Sendable (SessionLease) async throws -> PortalReadAuthority,
        clock: any MonotonicClock,
        wallTime: @escaping @Sendable () -> Date = { Date() },
        recordID: @escaping @Sendable (PortalResourceKey) async throws -> PortalAppIDRecordID,
        responseProfile: PortalCertificateResponseProfile? = nil,
        enabledDeviceStatus: @escaping @Sendable (String, AppleDeveloperProgram) -> Bool = { _, _ in false },
        mutationAdmission: ScopedPortalMutationAdmission? = nil
    ) {
        self.transport = transport
        self.readAuthority = readAuthority
        self.clock = clock
        self.wallTime = wallTime
        self.recordID = recordID
        self.responseProfile = responseProfile
        self.enabledDeviceStatus = enabledDeviceStatus
        self.mutationAdmission = mutationAdmission
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        let authority = try await validate(session, purpose: .portalRead, deadline: session.deadline)
        let request = try Self.classic(.teams, team: nil, deadline: session.deadline)
        let reply = try await read(request, authority: authority, purpose: .portalRead)
        let wire = try Self.decode(Teams.self, reply: reply, classic: true)
        try Self.validateStatus(wire, scope: session.scope.scope)
        try Self.validateCount(wire.teams.count, scope: session.scope.scope)
        let results = try wire.teams.map {
            try $0.descriptor(account: session.scope.accountID)
        }
        guard Set(results.map(\.accountTeam)).count == results.count else {
            throw PortalTransportFailure.make(.integrityFailure, scope: session.scope.scope)
        }
        try await requireCurrent(authority, purpose: .portalRead, deadline: request.deadline)
        return results
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        try query.validate(session: session, at: clock.now())
        if query.page.offset != 0 {
            let authority = try await validate(session, purpose: .portalRead, deadline: query.deadline)
            guard let collection = collections[query.kind], collection.authority == authority,
                  Int(query.page.offset) < collection.resources.count else {
                throw PortalTransportFailure.make(.staleGeneration, scope: query.scope.scope)
            }
            return try page(query, from: collection)
        }

        let ticket = ListTicket(scope: query.scope)
        started[query.kind] = ticket
        let authority = try await validate(session, purpose: .portalRead, deadline: query.deadline)
        let listing = try await list(query.kind, authority: authority, deadline: query.deadline,
                                     purpose: .portalRead, allowsEmptyProfileRead: true)
        guard started[query.kind] == ticket else {
            throw PortalTransportFailure.make(.staleGeneration, scope: query.scope.scope)
        }
        let (next, revisionOverflow) = revision.addingReportingOverflow(1)
        guard !revisionOverflow else {
            throw PortalTransportFailure.make(.unavailable, scope: query.scope.scope)
        }
        let collection = Collection(authority: authority, revision: try PortalSnapshotRevision(rawValue: next),
            fetchedAt: listing.fetchedAt, resources: listing.resources, appIdExpirations: listing.appIdExpirations)
        let result = try page(query, from: collection)
        revision = next
        collections[query.kind] = collection
        return result
    }

    func manualAppIdInventory(_ session: SessionLease, deadline: MonotonicDeadline) async throws
    -> ManualAppIdManagement.Inventory {
        let scope = session.scope
        let query = try PortalQuery(scope: scope, kind: .appID, page: PortalPageRequest(), deadline: deadline)
        let first = try await resources(query, session: session)
        let authority = try await validate(session, purpose: .portalRead, deadline: deadline)
        guard let current = collections[.appID], current.authority == authority,
              current.revision == first.revision else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
        }
        let items = try current.resources.map { resource in
            guard case .appID(let descriptor) = resource else {
                throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
            }
            return ManualAppIdManagement.Inventory.Item(descriptor: descriptor,
                expiresAt: current.appIdExpirations[descriptor.key])
        }
        try checkpoint(deadline: deadline, scope: scope.scope)
        return ManualAppIdManagement.Inventory(scope: scope, revision: first.revision,
                                              observedAt: current.fetchedAt, items: items)
    }

    func requireCurrentProfileInventory(_ inventory: ManualProfilePortalCrud.Inventory, session: SessionLease,
                                        deadline: MonotonicDeadline) async throws {
        let authority = try await validate(session, purpose: .portalRead, deadline: deadline)
        guard inventory.scope == session.scope, let current = collections[.profile],
              current.authority == authority, current.revision == inventory.revision,
              current.resources.count == inventory.profiles.count else {
            throw PortalTransportFailure.make(.staleGeneration, scope: session.scope.scope)
        }
    }

    func downloadExistingProfile(_ profile: PortalProfileDescriptor, revision: PortalSnapshotRevision,
                                 session: SessionLease, deadline: MonotonicDeadline) async throws -> ManualProfileDownload {
        let scope = session.scope.scope
        let authority = try await validate(session, purpose: .portalRead, deadline: deadline)
        guard let teamID = session.scope.teamID, let uuid = profile.profileUUID,
              let current = collections[.profile], current.authority == authority,
              current.revision == revision, current.resources.contains(.profile(profile)) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        let resourceID = profile.key.resourceID.rawValue
        let request = try Self.classic(ClassicResource.manualProfileDownload.rawValue,
            fields: ["provisioningProfileId": resourceID], team: teamID, deadline: deadline)
        let reply = try await read(request, authority: authority, purpose: .portalRead)
        let wire = try Self.decode(ManualProfileReply.self, reply: reply, classic: true)
        try Self.validateStatus(wire, scope: scope)
        guard let row = wire.provisioningProfile,
              row.provisioningProfileId.map({ $0 == resourceID }) ?? true,
              row.UUID.map({ Foundation.UUID(uuidString: $0) == uuid }) ?? true else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        let candidate = try ManualProfileDownload(cms: row.encodedProfile, profile: profile,
            revision: revision, scope: session.scope, deadline: deadline)
        try await requireCurrent(authority, purpose: .portalRead, deadline: deadline)
        guard collections[.profile]?.revision == revision else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope)
        }
        return candidate
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        try await mutate(command, session: session, effect: effect, device: nil)
    }

    func submitAcquisition(_ command: PortalCommand, effect: EffectIntent,
                           configuration: ConfigurationRevision, session: SessionLease) async throws -> PortalReceipt {
        guard case .submitCertificateCSR = command.mutation, let mutationAdmission else {
            throw PortalTransportFailure.make(.unavailable, scope: command.scope.scope)
        }
        let authority = try await validate(session, purpose: .portalMutation, deadline: effect.deadline)
        guard authority.configuration == configuration else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        return try await mutationAdmission.run(command, effect: effect, authority: authority, requiresAcquisition: true) {
            try await self.requireCurrent(authority, purpose: .portalMutation, deadline: effect.deadline)
        }
    }

    func certificateAcquisitionReceipt(_ command: PortalCommand, effect: EffectIntent,
        configuration: ConfigurationRevision, session: SessionLease) async throws -> PortalReceipt? {
        guard case .submitCertificateCSR(_, let request) = command.mutation, let mutationAdmission,
              command.scope == session.scope else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        let authority = try await validate(session, purpose: .portalRead, deadline: effect.deadline)
        guard authority.configuration == configuration else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        let journal = try await mutationAdmission.history(effect)
        try await requireCurrent(authority, purpose: .portalRead, deadline: effect.deadline)
        guard let journal else { return nil }
        try journal.validateAcquisition(command, effect: effect, usage: request.usage.rawValue)
        return journal.status == .notDispatched ? nil : try mutationAdmission.receipt(journal, command: command, effect: effect)
    }

    func issuedCertificate(_ command: PortalCommand, effect: EffectIntent, receipt: PortalReceipt,
        configuration: ConfigurationRevision, session: SessionLease) async throws -> IssuedCertificateMaterial {
        guard receipt.certainty == .confirmed, receipt.resourceResults.count == 1,
              let resource = receipt.resourceResults.first?.createdResource,
              try await certificateAcquisitionReceipt(command, effect: effect, configuration: configuration, session: session) == receipt else {
            throw PortalTransportFailure.make(.integrityFailure, scope: command.scope.scope)
        }
        let authority = try await validate(session, purpose: .portalRead, deadline: effect.deadline)
        guard authority.configuration == configuration else {
            throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
        }
        let listed = try await list(.certificate, authority: authority, deadline: effect.deadline, purpose: .portalRead,
                                    issuedCertificate: resource)
        guard let leaf = listed.issuedCertificateDER,
              try await certificateAcquisitionReceipt(command, effect: effect, configuration: configuration, session: session) == receipt else {
            throw PortalTransportFailure.make(.integrityFailure, scope: command.scope.scope)
        }
        return try IssuedCertificateMaterial(receipt: receipt, leafDER: leaf)
    }

    func registerDevice(_ command: PortalCommand, session: SessionLease, effect: EffectIntent,
                        device: SelectedRegistrationDevice) async throws -> PortalReceipt {
        guard case .registerDevice(_, let identifier, _) = command.mutation,
              identifier.rawValue == device.peer.liveIdentifier.rawValue,
              device.context.operation == command.operation,
              device.context.deadline.instant >= effect.deadline.instant else {
            throw PortalTransportFailure.make(.invalidInput, scope: command.scope.scope)
        }
        return try await mutate(command, session: session, effect: effect, device: device)
    }

    private func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent,
                        device: SelectedRegistrationDevice?) async throws -> PortalReceipt {
        guard let mutationAdmission, command.observedPolicy != nil else {
            throw PortalTransportFailure.make(.unavailable, scope: command.scope.scope)
        }
        let authority = try await validate(session, purpose: .portalMutation, deadline: effect.deadline)
        let receipt = try await mutationAdmission.run(command, effect: effect, authority: authority, device: device) {
            try await self.requireCurrent(authority, purpose: .portalMutation, deadline: effect.deadline)
        }
        // A confirmed or uncertain effect invalidates the affected device,
        // App ID or profile inventory, including in-flight observations.
        for key in command.resourceKeys {
            guard let kind = PortalResourceKind(rawValue: key.kind.rawValue),
                  kind == .device || kind == .profile || kind == .appID else {
                continue
            }
            if started[kind]?.scope == command.scope { started[kind] = nil }
            if collections[kind]?.authority.lease.scope == command.scope { collections[kind] = nil }
        }
        return receipt
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        let expected = try AccountTeamScope(scope: intent.scope, generations: intent.generations)
        guard intent.kind == .portalMutation, expected == session.scope,
              let teamID = expected.teamID else {
            throw PortalTransportFailure.make(.staleGeneration, scope: intent.scope)
        }
        let team = AccountTeamKey(accountID: expected.accountID, appleTeamID: teamID)
        let keys = try intent.subjectIDs.compactMap { subject -> PortalResourceKey? in
            guard case .accountTeamResource(let resource) = subject else { return nil }
            return try PortalResourceKey(identity: resource)
        }
        guard (1...2).contains(keys.count), Set(keys).count == keys.count,
              Set(intent.subjectIDs) == Set([.team(team)] + keys.map(\.evidenceSubject)),
              intent.subjectIDs.count == keys.count + 1,
              keys.allSatisfy({ $0.accountTeam == team }) else {
            throw PortalTransportFailure.make(.invalidInput, scope: intent.scope)
        }
        let authority = try await validate(session, purpose: .portalRead, deadline: intent.deadline)
        let history = try await mutationAdmission?.history(intent)
        var listings: [PortalResourceKind: Listing] = [:]
        var observed: [PortalResourceObservation] = []
        for key in keys {
            guard let kind = PortalResourceKind(rawValue: key.kind.rawValue) else {
                throw PortalTransportFailure.make(.invalidInput, scope: intent.scope)
            }
            let listing: Listing
            if let existing = listings[kind] {
                listing = existing
            } else {
                listing = try await list(kind, authority: authority, deadline: intent.deadline, purpose: .portalRead)
                listings[kind] = listing
            }
            let state = try Self.reconciledState(key: key, listing: listing, history: history)
            observed.append(PortalResourceObservation(key: key, state: state))
        }
        try await requireCurrent(authority, purpose: .portalRead, deadline: intent.deadline)
        let result = try PortalObservation(attemptID: intent.attemptID,
            observation: Observation(id: ObservationID(rawValue: UUID()), operationID: intent.operationID,
                effectID: intent.effectID, scope: intent.scope, generations: intent.generations,
                subjectIDs: intent.subjectIDs, observedAt: wallTime(),
                evidence: RedactedEvidence(level: .independentlyObserved, expectedDigest: intent.desiredDigest)),
            certainty: .unknown, resources: observed)
        try result.validate(intent: intent, session: session, at: clock.now())
        return result
    }

    private static func reconciledState(key: PortalResourceKey, listing: Listing,
                                        history: PortalMutationJournalRecord?) throws -> PortalResourceState {
        let matches: [PortalResource]
        let created = history?.results.first(where: { $0.key == key.identity })?.createdResource
        if let created {
            let exact = try PortalResourceKey(identity: created)
            matches = listing.resources.filter { $0.key == exact }
        } else if let route = history?.claim.route, route.assignsResourceID {
            switch route {
            case .addDevice:
                let identifier = try PortalDeviceIdentifier(rawValue: key.resourceID.rawValue)
                matches = listing.resources.filter {
                    if case .device(let device) = $0 { return device.identifier.namesSameDevice(as: identifier) }
                    return false
                }
            case .addAppID:
                matches = listing.resources.filter {
                    if case .appID(let app) = $0 { return app.bundleIdentifier.rawValue == key.resourceID.rawValue }
                    return false
                }
            case .addAppGroup:
                matches = listing.resources.filter {
                    if case .appGroup(let group) = $0 { return group.identifier.rawValue == key.resourceID.rawValue }
                    return false
                }
            default:
                // The ordinary certificate and profile projections lack the full
                // issuance details needed to identify an unresolved candidate.
                return .unknown
            }
        } else {
            matches = listing.resources.filter { $0.key == key }
        }
        guard matches.count <= 1 else { return .unknown }
        guard let resource = matches.first else { return .absent }
        return .present(version: resourceVersion(resource), stateDigest: listing.digest)
    }

    func observeCertificate(_ binding: PortalCertificateRevocationBinding, resource: PortalResourceKey,
                            material: IdentityCertificateMaterialRead, session: SessionLease) async throws
    -> PortalCertificateObservation {
        let authority = try await validate(session, purpose: .portalMutation, deadline: binding.intent.deadline)
        guard try authority.certificateRoute() == binding.route, responseProfile?.route == binding.route,
              authority.configuration == binding.configurationRevision,
              binding.intent.scope == session.scope, binding.sessionLeaseID == session.leaseID else {
            throw PortalTransportFailure.make(.unavailable, scope: session.scope.scope)
        }
        let result = try await list(.certificate, authority: authority, deadline: binding.intent.deadline,
                                    purpose: .portalMutation)
        return try PortalCertificateObservation(binding: binding, resource: resource, material: material,
            rows: result.certificateRows, completeness: .complete, route: binding.route,
            requestID: result.requestID, startedAt: result.startedAt, completedAt: result.completedAt,
            session: session, at: clock.now())
    }

    private func list(_ kind: PortalResourceKind, authority: PortalReadAuthority,
                      deadline: MonotonicDeadline, purpose: ApplePurpose,
                      allowsEmptyProfileRead: Bool = false, issuedCertificate: PortalResourceKey? = nil) async throws -> Listing {
        let scope = authority.lease.scope
        guard let teamID = scope.teamID else { throw PortalTransportFailure.make(.invalidInput, scope: scope.scope) }
        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID)
        let request: PortalWireRequest
        if kind == .certificate {
            let route = try authority.certificateRoute()
            request = try Self.certificateRequest(route: route, team: teamID, deadline: deadline)
        } else if let resource = ClassicResource(kind) {
            request = try Self.classic(resource, team: teamID, deadline: deadline)
        } else {
            throw PortalTransportFailure.make(.invalidInput, scope: scope.scope)
        }
        let startedAt = clock.now()
        let reply = try await read(request, authority: authority, purpose: purpose)
        let completedAt = clock.now()
        let resources: [PortalResource]
        var certificateRows: [PortalCertificateListRow] = []
        var issuedCertificateDER: Data?
        var appIdExpirations: [PortalResourceKey: Date] = [:]
        switch kind {
        case .device:
            let wire = try Self.decode(Devices.self, reply: reply, classic: true)
            try Self.validateStatus(wire, scope: scope.scope)
            try Self.validateCount(wire.devices.count, scope: scope.scope)
            resources = try wire.devices.map { row in
                let enabled = row.status.map { enabledDeviceStatus($0, authority.program) } ?? false
                return try row.resource(team, enabled: enabled)
            }
        case .appGroup:
            let wire = try Self.decode(Groups.self, reply: reply, classic: true)
            try Self.validateStatus(wire, scope: scope.scope)
            try Self.validateCount(wire.applicationGroupList.count, scope: scope.scope)
            resources = try wire.applicationGroupList.map { try $0.resource(team) }
        case .appID:
            let wire = try Self.decode(AppIDs.self, reply: reply, classic: true)
            try Self.validateStatus(wire, scope: scope.scope)
            try Self.validateCount(wire.appIds.count, scope: scope.scope)
            var decoded: [PortalResource] = []
            for row in wire.appIds {
                let key = try PortalResourceKey(accountTeam: team, kind: .appID, resourceID: row.appIdId)
                let id: PortalAppIDRecordID
                do {
                    id = try await recordID(key)
                } catch let failure as Failure {
                    throw failure
                } catch {
                    throw PortalTransportFailure.make(.persistenceFailure, scope: scope.scope)
                }
                try checkpoint(deadline: deadline, scope: scope.scope)
                decoded.append(try row.resource(key, id: id))
                appIdExpirations[key] = row.expirationDate?.value
            }
            let identifiers = decoded.compactMap { resource -> PortalAppIDRecordID? in
                guard case .appID(let appID) = resource else { return nil }
                return appID.recordID
            }
            guard Set(identifiers).count == decoded.count else {
                throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
            }
            resources = decoded
        case .profile:
            let wire = try Self.decode(Profiles.self, reply: reply, classic: true)
            try Self.validateStatus(wire, scope: scope.scope)
            if let profiles = wire.provisioningProfiles {
                try Self.validateCount(profiles.count, scope: scope.scope)
                resources = try profiles.map { try $0.resource(team) }
            } else {
                // SideSign supports a missing profile array on a successful list. This can
                // render an empty inventory but supplies no absence evidence to reconciliation.
                guard allowsEmptyProfileRead, wire.resultCode == 0 else {
                    throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
                }
                resources = []
            }
        case .certificate:
            let wire = try Self.decode(Certificates.self, reply: reply, classic: false)
            try Self.validateStatus(wire, scope: scope.scope)
            try Self.validateCount(wire.data.count, scope: scope.scope)
            var decoded: [PortalResource] = []
            for row in wire.data {
                let status: PortalCertificateStatus
                if authority.program == .paid, responseProfile?.route == .developerPortal, let raw = row.attributes.status {
                    status = responseProfile?.statuses[raw] ?? .unknown
                } else {
                    status = .unknown
                }
                let leaf = try row.leaf()
                let observation = try PortalCertificateListRow(
                    resource: PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: row.id),
                    leafDER: leaf, status: row.attributes.status == nil ? nil : status)
                if observation.resource == issuedCertificate { issuedCertificateDER = leaf }
                certificateRows.append(observation)
                decoded.append(.certificate(try PortalCertificateDescriptor(key: observation.resource,
                    certificateID: observation.certificateID, publicKeyFingerprint: nil, status: status,
                    version: .unversioned, expiresAt: row.attributes.expirationDate?.value)))
            }
            resources = decoded
        }
        guard Set(resources.map(\.key)).count == resources.count else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
        }
        try await requireCurrent(authority, purpose: purpose, deadline: deadline)
        return Listing(resources: resources, appIdExpirations: appIdExpirations, certificateRows: certificateRows, issuedCertificateDER: issuedCertificateDER,
            digest: try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: reply.body))),
            requestID: reply.requestID, startedAt: startedAt, completedAt: completedAt, fetchedAt: wallTime())
    }

    private func page(_ query: PortalQuery, from collection: Collection) throws -> PortalSnapshot {
        let offset = Int(query.page.offset)
        guard offset <= collection.resources.count else {
            throw PortalTransportFailure.make(.invalidInput, scope: query.scope.scope)
        }
        let end = min(offset + Int(query.page.limit), collection.resources.count)
        let next = end < collection.resources.count
            ? try PortalPageRequest(offset: UInt32(end), limit: query.page.limit) : nil
        let snapshot = try PortalSnapshot(scope: query.scope, kind: query.kind, revision: collection.revision,
            page: query.page, resources: Array(collection.resources[offset..<end]), nextPage: next,
            fetchedAt: collection.fetchedAt)
        try snapshot.validate(query: query, session: collection.authority.lease, at: clock.now())
        return snapshot
    }

    private func validate(_ session: SessionLease, purpose: ApplePurpose, deadline: MonotonicDeadline) async throws
    -> PortalReadAuthority {
        try checkpoint(deadline: deadline, scope: session.scope.scope)
        try session.validate(scope: session.scope, purpose: purpose, at: clock.now())
        guard deadline.instant <= session.deadline.instant else {
            throw PortalTransportFailure.make(.invalidInput, scope: session.scope.scope)
        }
        let current: PortalReadAuthority
        do {
            current = try await readAuthority(session)
        } catch let failure as Failure {
            throw failure
        } catch {
            try checkpoint(deadline: deadline, scope: session.scope.scope)
            throw PortalTransportFailure.make(.unavailable, scope: session.scope.scope)
        }
        try checkpoint(deadline: deadline, scope: session.scope.scope)
        guard current.lease == session else {
            throw PortalTransportFailure.make(.staleGeneration, scope: session.scope.scope)
        }
        return current
    }

    private func requireCurrent(_ authority: PortalReadAuthority, purpose: ApplePurpose,
                                deadline: MonotonicDeadline) async throws {
        if try await validate(authority.lease, purpose: purpose, deadline: deadline) != authority {
            throw PortalTransportFailure.make(.staleGeneration, scope: authority.lease.scope.scope)
        }
    }

    private func checkpoint(deadline: MonotonicDeadline, scope: Scope) throws {
        guard !Task.isCancelled else { throw PortalTransportFailure.make(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else {
            throw PortalTransportFailure.make(.deadlineExceeded, scope: scope)
        }
    }

    private func read(_ request: PortalWireRequest, authority: PortalReadAuthority, purpose: ApplePurpose) async throws
    -> PortalWireReply {
        let scope = authority.lease.scope.scope
        let first: PortalWireReply?
        do {
            first = try await transport.read(request, session: authority.lease)
        } catch let failure as Failure where failure.retry == .safeRead && failure.code == .transportFailure {
            // One fresh attempt for an explicitly retryable read, under the same deadline and authority.
            first = nil
        } catch {
            try checkpoint(deadline: request.deadline, scope: scope)
            throw PortalTransportFailure.make(.transportFailure, scope: scope)
        }
        let reply: PortalWireReply
        let sent: PortalWireRequest
        if let first {
            reply = first
            sent = request
        } else {
            try await requireCurrent(authority, purpose: purpose, deadline: request.deadline)
            // The request ID is local correlation. The pinned classic envelope also carries it.
            sent = try Self.retry(request)
            do {
                reply = try await transport.read(sent, session: authority.lease)
            } catch {
                try checkpoint(deadline: request.deadline, scope: scope)
                throw PortalTransportFailure.make(.transportFailure, scope: scope, retry: .safeRead)
            }
        }
        try checkpoint(deadline: request.deadline, scope: scope)
        guard reply.requestID == sent.id, reply.url == sent.url,
              (200..<300).contains(reply.status), !reply.body.isEmpty,
              reply.body.count <= PrivateStore.maximumBatchBytes, reply.complete else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        return reply
    }

    private static func resourceVersion(_ resource: PortalResource) -> PortalResourceVersion {
        switch resource {
        case .device(let value): value.version
        case .appID(let value): value.version
        case .appGroup(let value): value.version
        case .certificate(let value): value.version
        case .profile(let value): value.version
        }
    }
}

private enum ClassicResource: String, CaseIterable {
    case teams = "listTeams.action"
    case devices = "ios/listDevices.action"
    case appIDs = "ios/listAppIds.action"
    case groups = "ios/listApplicationGroups.action"
    case profiles = "ios/listProvisioningProfiles.action"
    case manualProfileDownload = "ios/downloadProvisioningProfile.action"

    init?(_ kind: PortalResourceKind) {
        switch kind {
        case .device: self = .devices
        case .appID: self = .appIDs
        case .appGroup: self = .groups
        case .profile: self = .profiles
        case .certificate: return nil
        }
    }
}

extension SideSignPortalAdapter {
    private static let classicContentType = "text/x-xml-plist"
    private static let jsonContentType = "application/vnd.api+json"

    private static func classic(_ resource: ClassicResource, team: AppleTeamID?,
                                deadline: MonotonicDeadline) throws -> PortalWireRequest {
        try classic(resource.rawValue, fields: resource == .profiles ? ["includeTeamProfiles": true] : [:],
                    team: team, deadline: deadline)
    }

    static func classic(_ action: String, fields: [String: Any], team: AppleTeamID?,
                        deadline: MonotonicDeadline) throws -> PortalWireRequest {
        let id = RequestID(rawValue: UUID())
        var parameters = fields
        guard ClassicResource.allCases.contains(where: { $0.rawValue == action })
                || SideSignPortalMutationRoute.allCases.contains(where: { "ios/" + $0.rawValue == action }),
              Set(parameters.keys).isDisjoint(with: ["clientId", "protocolVersion", "requestId", "teamId"]),
              let url = URL(string: "https://developerservices2.apple.com/services/QH65B2/\(action)?clientId=XABBG36SBA") else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        parameters["clientId"] = "XABBG36SBA"
        parameters["protocolVersion"] = "QH65B2"
        parameters["requestId"] = id.rawValue.uuidString.uppercased()
        if let team { parameters["teamId"] = team.rawValue }
        let body = try PropertyListSerialization.data(fromPropertyList: parameters, format: .xml, options: 0)
        guard body.count <= PrivateStore.maximumBatchBytes else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        return PortalWireRequest(id: id, url: url, methodOverride: nil,
                                 contentType: classicContentType, body: body, deadline: deadline)
    }

    private static func retry(_ request: PortalWireRequest) throws -> PortalWireRequest {
        let id = RequestID(rawValue: UUID())
        var body = request.body
        if request.contentType == classicContentType {
            guard var properties = try PropertyListSerialization.propertyList(
                from: request.body, format: nil
            ) as? [String: Any] else { throw PortalTransportFailure.make(.integrityFailure) }
            properties["requestId"] = id.rawValue.uuidString.uppercased()
            body = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
        }
        return PortalWireRequest(id: id, url: request.url, methodOverride: request.methodOverride,
                                 contentType: request.contentType, body: body, deadline: request.deadline)
    }

    static func certificateRequest(route: PortalCertificateListRoute, team: AppleTeamID,
                                   deadline: MonotonicDeadline, revocation: PortalResourceKey? = nil) throws
    -> PortalWireRequest {
        let endpoint = route == .developerPortal
            ? "https://developer.apple.com/services-account/v1/certificates"
            : "https://developerservices2.apple.com/services/v1/certificates"
        guard var url = URL(string: endpoint) else { throw PortalTransportFailure.make(.invariantViolation) }
        if let revocation {
            let id = revocation.resourceID.rawValue
            guard revocation.kind == .certificate,
                  revocation.accountTeam.appleTeamID == team, id != ".", id != ".." else {
                throw PortalTransportFailure.make(.invalidInput)
            }
            url.appendPathComponent(id)
        }
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "teamId", value: team.rawValue)]
        guard let query = components.percentEncodedQuery else { throw PortalTransportFailure.make(.invalidInput) }
        let body = try JSONSerialization.data(withJSONObject: ["urlEncodedQueryParams": query])
        return PortalWireRequest(id: RequestID(rawValue: UUID()), url: url,
            methodOverride: revocation == nil ? "GET" : "DELETE", contentType: jsonContentType,
            body: body, deadline: deadline)
    }

    private static func decode<T: Decodable>(_ type: T.Type, reply: PortalWireReply, classic: Bool) throws -> T {
        do {
            if classic, PortalXMLMembers.accepts(reply.body),
               let value = try? PropertyListDecoder().decode(type, from: reply.body) { return value }
            guard uniqueJSONMembers(reply.body) else { throw PortalTransportFailure.make(.integrityFailure) }
            return try JSONDecoder().decode(type, from: reply.body)
        } catch {
            throw PortalTransportFailure.make(.integrityFailure)
        }
    }

    private static func uniqueJSONMembers(_ data: Data) -> Bool {
        BoundedJSONMembers.accepts(data, maximumBytes: PrivateStore.maximumBatchBytes,
            maximumArrayCount: 1_024 * PortalPageRequest.maximumPageSize,
            maximumMembers: PrivateStore.maximumBatchBytes / 4)
    }

    private static func validateStatus(_ wire: some ListEnvelope, scope: Scope) throws {
        guard wire.resultCode.map({ $0 == 0 }) ?? true, wire.errors?.isEmpty ?? true,
              wire.nextLink == nil else {
            throw PortalTransportFailure.make(.backendFailure, scope: scope)
        }
    }

    private static func validateCount(_ count: Int, scope: Scope) throws {
        // Same ceiling as the existing 1,024 bounded-page discovery contract.
        guard count <= 1_024 * PortalPageRequest.maximumPageSize else {
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        }
    }

    private protocol ListEnvelope {
        var resultCode: Int? { get }
        var errors: [WireError]? { get }
        var nextLink: String? { get }
    }

    private struct WireError: Decodable {
        let code: String?
    }

    private struct Teams: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
        let teams: [TeamRow]
    }

    private struct TeamRow: Decodable {
        struct Membership: Decodable { let name: String? }
        let teamId: String
        let name: String
        let teamType: Int?
        let type: String?
        let memberships: [Membership]?

        private enum CodingKeys: String, CodingKey { case teamId, name, teamType, type, memberships }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            teamId = try fields.decode(String.self, forKey: .teamId)
            name = try fields.decode(String.self, forKey: .name)
            // Use the independently typed membership fields when an alternate representation is unsupported.
            // A recognized explicit unknown remains unknown.
            let reportedType = try? fields.decode(Int.self, forKey: .teamType)
            teamType = reportedType.flatMap { (0...3).contains($0) ? $0 : nil }
            type = try fields.decodeIfPresent(String.self, forKey: .type)
            memberships = try fields.decodeIfPresent([Membership].self, forKey: .memberships)
        }

        func descriptor(account: AccountID) throws -> TeamDescriptor {
            let kind: AppleTeamKind
            let program: AppleDeveloperProgram
            switch teamType {
            case 1: (kind, program) = (.organization, .paid)
            case 2: (kind, program) = (.individual, .paid)
            case 3: (kind, program) = (.individual, .free)
            case nil where type == "Company/Organization": (kind, program) = (.organization, .paid)
            case nil where type == "Individual":
                kind = .individual
                if let memberships, memberships.count == 1,
                   memberships.first?.name?.localizedCaseInsensitiveContains("free") == true {
                    program = .free
                } else {
                    program = .unknown
                }
            default: (kind, program) = (.unknown, .unknown)
            }
            return try TeamDescriptor(accountTeam: AccountTeamKey(accountID: account,
                appleTeamID: AppleTeamID(rawValue: teamId)), displayName: PortalDisplayName(rawValue: name),
                kind: kind, program: program, status: .unknown)
        }
    }

    private struct Devices: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
        let devices: [DeviceRow]
    }

    private struct DeviceRow: Decodable {
        let deviceId: String
        let deviceNumber: String
        let name: String
        let status: String?
        func resource(_ team: AccountTeamKey, enabled: Bool) throws -> PortalResource {
            let state: PortalDeviceStatus
            switch status {
            case "d": state = .disabled
            // M05 can supply a status mapping for a qualified wire profile. Absence and
            // previously unrecognized codes stay unknown, even when the device is listed.
            default: state = enabled ? .enabled : .unknown
            }
            return .device(try PortalDeviceDescriptor(
                key: PortalResourceKey(accountTeam: team, kind: .device, resourceID: deviceId),
                identifier: PortalDeviceIdentifier(rawValue: deviceNumber), displayName: PortalDisplayName(rawValue: name),
                status: state, version: .unversioned))
        }
    }

    private struct Groups: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
        let applicationGroupList: [GroupRow]
    }

    private struct GroupRow: Decodable {
        let applicationGroup: String
        let identifier: String
        let name: String
        func resource(_ team: AccountTeamKey) throws -> PortalResource {
            .appGroup(try PortalAppGroupDescriptor(
                key: PortalResourceKey(accountTeam: team, kind: .appGroup, resourceID: applicationGroup),
                identifier: PortalGroupIdentifier(rawValue: identifier), displayName: PortalDisplayName(rawValue: name),
                version: .unversioned))
        }
    }

    private struct AppIDs: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
        let appIds: [AppIDRow]
    }

    private struct AppIDRow: Decodable {
        enum Feature: Decodable {
            case flag(Bool)
            init(from decoder: any Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let flag = try? c.decode(Bool.self) { self = .flag(flag) }
                else if let flag = Bool(try c.decode(String.self)) { self = .flag(flag) }
                else { throw PortalTransportFailure.make(.integrityFailure) }
            }
        }
        let appIdId: String
        let identifier: String
        let name: String
        let features: [String: Feature]?
        let expirationDate: WireDate?
        func resource(_ key: PortalResourceKey, id: PortalAppIDRecordID) throws -> PortalResource {
            guard features.map({ $0.count <= 128 }) ?? true else {
                throw PortalTransportFailure.make(.integrityFailure)
            }
            let capabilities = try (features ?? [:]).map { key, feature in
                let identifier = try PortalCapabilityIdentifier(rawValue: key)
                switch feature {
                case .flag(let enabled): return PortalCapabilitySetting(identifier: identifier, enabled: enabled)
                }
            }
            // This listing supplies capability values but no authoritative association list.
            // Associations are outside the selected read projection and never enable a mutation.
            return .appID(try PortalAppIDDescriptor(recordID: id, key: key,
                bundleIdentifier: PortalBundleIdentifier(rawValue: identifier), displayName: PortalDisplayName(rawValue: name),
                capabilities: capabilities, appGroupKeys: [], version: .unversioned))
        }
    }

    private struct ManualProfileReply: Decodable, ListEnvelope {
        struct Row: Decodable {
            let provisioningProfileId: String?
            let UUID: String?
            let encodedProfile: Data
        }

        let resultCode: Int?
        let errors: [WireError]?
        let provisioningProfile: Row?
        var nextLink: String? { nil }
    }

    private struct Profiles: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
        let provisioningProfiles: [ProfileRow]?
    }

    private struct ProfileRow: Decodable {
        struct ProfileApp: Decodable { let identifier: String }
        let provisioningProfileId: String?
        let UUID: String
        let dateExpire: WireDate
        let appId: ProfileApp?
        let deviceIds: [String]?

        func resource(_ team: AccountTeamKey) throws -> PortalResource {
            guard let resourceID = provisioningProfileId, let uuid = Foundation.UUID(uuidString: UUID),
                  deviceIds.map({ $0.count <= 256 }) ?? true else {
                throw PortalTransportFailure.make(.integrityFailure)
            }
            return .profile(try PortalProfileDescriptor(
                key: PortalResourceKey(accountTeam: team, kind: .profile, resourceID: resourceID),
                profileID: nil, profileUUID: uuid,
                bundleIdentifier: appId.map { try PortalBundleIdentifier(rawValue: $0.identifier) },
                certificateIDs: [], certificateKeys: [],
                deviceKeys: (deviceIds ?? []).map { try PortalResourceKey(accountTeam: team, kind: .device, resourceID: $0) },
                appGroupKeys: [], version: .unversioned, expiresAt: dateExpire.value))
        }
    }

    private struct Certificates: Decodable, ListEnvelope {
        struct Links: Decodable { let next: String? }
        let links: Links?
        var nextLink: String? { links?.next }
        let resultCode: Int?
        let errors: [WireError]?
        let data: [CertificateRow]
    }

    private struct CertificateRow: Decodable {
        struct Attributes: Decodable {
            let certificateContent: String
            let status: String?
            let expirationDate: WireDate?

            private enum Keys: CodingKey { case certificateContent, status, expirationDate }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: Keys.self)
                certificateContent = try fields.decode(String.self, forKey: .certificateContent)
                // Explicit null must never acquire the free route's omitted-field semantics.
                status = fields.contains(.status) ? try fields.decode(String.self, forKey: .status) : nil
                expirationDate = try fields.decodeIfPresent(WireDate.self, forKey: .expirationDate)
            }
        }
        let id: String
        let type: String
        let attributes: Attributes

        func leaf() throws -> Data {
            let limit = IdentityCertificateMaterialRead.maximumTotalBytes
            guard type == "certificates", attributes.certificateContent.utf8.count <= ((limit + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: attributes.certificateContent), bytes.count <= limit,
                  let certificate = SecCertificateCreateWithData(nil, bytes as CFData),
                  SecCertificateCopyData(certificate) as Data == bytes else {
                throw PortalTransportFailure.make(.integrityFailure)
            }
            return bytes
        }
    }

    private struct WireDate: Decodable {
        let value: Date
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let date = try? c.decode(Date.self) { value = date }
            else if let date = ISO8601DateFormatter().date(from: try c.decode(String.self)) { value = date }
            else { throw PortalTransportFailure.make(.integrityFailure) }
        }
    }
}

extension SideSignPortalAdapter {
    /// M05 assigns its own operation and effect after M06 pins the exact identity.
    func prepareCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                      intent: IdentityEffectPrecondition,
                                      material: IdentityCertificateMaterialRead,
                                      signingSession: SessionLease, portalSession: SessionLease) async throws
    -> (PortalCertificateObservation, EffectIntent) {
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        let authority = try await validate(portalSession, purpose: .portalMutation, deadline: intent.deadline)
        let binding = try PortalCertificateRevocationBinding(intent: intent, identityEffect: request.intent,
            identity: request.identity, configurationRevision: request.configurationRevision, operation: operation,
            effectID: effectID, route: authority.certificateRoute(), signingSession: signingSession, portalSession: portalSession,
            at: clock.now())
        let observation = try await observeCertificate(binding, resource: request.resource, material: material,
                                                       session: portalSession)
        let effect = EffectIntent(operationID: operation.operationID, effectID: effectID,
            attemptID: operation.attemptID, planVersion: request.intent.planVersion, kind: .portalMutation,
            scope: request.owner.scope, generations: request.owner.generations,
            subjectIDs: [.team(request.resource.accountTeam), request.resource.evidenceSubject],
            desiredDigest: intent.desiredStateDigest, priorDigest: observation.digest.digest,
            deadline: intent.deadline, requiresObservation: true)
        return (observation, effect)
    }

    /// This entry point receives an exact owner intent and a certificate made available through
    /// the M06 material boundary. Generic PortalPort mutation and recovery issue no submission.
    func revokeCertificate(
        _ authorization: PortalCertificateAuthorization,
        material: IdentityCertificateMaterialRead,
        journal: PortalCertificateJournalAdmission
    ) async throws -> PortalCertificateJournalRecord {
        let original = authorization.original
        let binding = original.binding
        let scope = binding.intent.scope.scope
        let deadline = binding.intent.deadline
        if let existing = try await journal.read(authorization.identity) { return existing }
        guard let profile = responseProfile else { throw PortalTransportFailure.make(.unavailable, scope: scope) }
        let current = try await validate(authorization.portalSession, purpose: .portalMutation, deadline: deadline)
        guard try current.certificateRoute() == binding.route, profile.route == binding.route,
              current.configuration == binding.configurationRevision, original.resource.kind == .certificate else {
            throw PortalTransportFailure.make(.unavailable, scope: scope)
        }
        let request = try Self.certificateRequest(route: binding.route, team: original.resource.accountTeam.appleTeamID,
                                                  deadline: deadline, revocation: original.resource)
        let prepared: PortalPreparedRevocation
        do {
            prepared = try await transport.prepareRevocation(request, session: authorization.portalSession)
        } catch {
            try checkpoint(deadline: deadline, scope: scope)
            throw PortalTransportFailure.make(.transportFailure, scope: scope)
        }
        guard prepared.requestID == request.id else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        let reservation: PortalCertificateJournalRecord
        switch try await journal.reserve(authorization) {
        case .existing(let existing): return existing
        case .reserved(let reserved): reservation = reserved
        case .refused, .submitted: throw PortalTransportFailure.make(.invariantViolation, scope: scope)
        }
        let claim: PortalCertificateAdmissionResult
        do {
            let fresh = try await observeCertificate(binding, resource: original.resource, material: material,
                                                     session: authorization.portalSession)
            claim = try await journal.submit(authorization, fresh: fresh, expected: reservation, prepared: prepared)
        } catch {
            // The writer can prove non-dispatch only by consuming this same unclaimed row.
            if authorization.ownerLeafReference != nil,
               let record = try? await journal.closeUnclaimed(reservation) {
                return record
            }
            throw error
        }
        switch claim {
        case .reserved: throw PortalTransportFailure.make(.invariantViolation, scope: scope)
        case .existing(let existing): return existing
        case .refused(let record): return try await journal.record(delivery: record, outcome: .notDispatched)
        case .submitted(let record, let transfer):
            let outcome: PortalCertificateOutcome
            do {
                let reply = try await transfer.response()
                outcome = Self.certificateOutcome(request: request, reply: reply, profile: profile)
            } catch {
                outcome = .unknown
            }
            return try await journal.record(delivery: record, outcome: outcome)
        }
    }

    private struct ReplyStatus: Decodable, ListEnvelope {
        var nextLink: String? { nil }
        let resultCode: Int?
        let errors: [WireError]?
    }

    static func validateMutationAcknowledgement(_ reply: PortalWireReply, request: PortalWireRequest) throws {
        guard reply.requestID == request.id, reply.url == request.url, reply.complete,
              (200..<300).contains(reply.status), !reply.body.isEmpty, reply.body.count <= request.maximumResponseBytes else {
            throw PortalTransportFailure.make(.integrityFailure)
        }
        let status = try decode(ReplyStatus.self, reply: reply, classic: true)
        guard status.resultCode == 0, status.errors?.isEmpty ?? true else {
            throw PortalTransportFailure.make(.backendFailure)
        }
    }

    private static func certificateOutcome(request: PortalWireRequest, reply: PortalWireReply,
                                           profile: PortalCertificateResponseProfile) -> PortalCertificateOutcome {
        guard reply.requestID == request.id, reply.url == request.url, reply.complete,
              (100...599).contains(reply.status),
              !reply.body.isEmpty, reply.body.count <= request.maximumResponseBytes,
              uniqueJSONMembers(reply.body),
              let status = try? JSONDecoder().decode(ReplyStatus.self, from: reply.body) else {
            return .unknown
        }
        switch profile.outcome(request, reply) {
        case .confirmedSuccess where (200..<300).contains(reply.status)
            && status.resultCode == 0 && (status.errors?.isEmpty ?? true):
            return .confirmedSuccess
        case .confirmedRejection where (status.resultCode.map { $0 != 0 } ?? false)
            || (status.errors.map { !$0.isEmpty } ?? false):
            return .confirmedRejection
        case .partial: return .partial
        default: return .unknown
        }
    }
}


/// Checks dictionary member uniqueness for the XML plist encoding named by the pinned route.
/// PropertyListDecoder validates the plist schema after this bounded structural check.
private final class PortalXMLMembers: NSObject, XMLParserDelegate {
    private var frames: [Set<String>?] = []
    private var key: String?
    private var rejected = false

    static func accepts(_ data: Data) -> Bool {
        let validator = PortalXMLMembers()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = validator
        return parser.parse() && !validator.rejected && validator.frames.isEmpty
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        guard frames.count < 32, key == nil else { reject(parser); return }
        if elementName == "key" {
            guard let parent = frames.last, parent != nil else { reject(parser); return }
            key = ""
        }
        frames.append(elementName == "dict" ? Set<String>() : nil)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        key?.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard key != nil else { return }
        guard let decoded = String(data: CDATABlock, encoding: .utf8) else { reject(parser); return }
        key?.append(decoded)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        guard !frames.isEmpty else { reject(parser); return }
        frames.removeLast()
        if elementName == "key" {
            guard let key, let parent = frames.last, parent != nil else { reject(parser); return }
            if frames[frames.count - 1]?.insert(key).inserted != true { reject(parser) }
            self.key = nil
        }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        reject(parser)
    }

    private func reject(_ parser: XMLParser) {
        rejected = true
        parser.abortParsing()
    }
}
