import CryptoKit
import Foundation
import OpenSSLShim
@_spi(PortalTransport) import ByStoreDomain

protocol ManualProfilePortal: PortalPort {
    func requireCurrentProfileInventory(_ inventory: ManualProfilePortalCrud.Inventory, session: SessionLease,
                                        deadline: MonotonicDeadline) async throws
    func downloadExistingProfile(_ profile: PortalProfileDescriptor, revision: PortalSnapshotRevision,
                                 session: SessionLease, deadline: MonotonicDeadline) async throws -> ManualProfileDownload
}

/// Transient input to the owning protected profile workflow. M07 owns
/// trust verification and admission to its profile inventory.
struct ManualProfileDownload: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let maximumBytes = 1_048_576

    let scope: AccountTeamScope
    let resource: PortalResourceKey
    let inventoryRevision: PortalSnapshotRevision
    let profileUUID: UUID
    let profileID: ProfileID
    let cms: Data
    let deadline: MonotonicDeadline

    init(cms: Data, profile: PortalProfileDescriptor, revision: PortalSnapshotRevision,
         scope: AccountTeamScope, deadline: MonotonicDeadline) throws {
        guard let teamID = scope.teamID, let uuid = profile.profileUUID,
              profile.key.accountTeam == AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID),
              (1...Self.maximumBytes).contains(cms.count) else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
        }
        var content = Data(count: cms.count)
        defer { content.resetBytes(in: 0..<content.count) }
        var written = 0
        let extracted = cms.withUnsafeBytes { input in
            content.withUnsafeMutableBytes { output in
                bystore_profile_cms_plist(input.bindMemory(to: UInt8.self).baseAddress, input.count,
                    output.bindMemory(to: UInt8.self).baseAddress, output.count, &written)
            }
        }
        guard extracted == 1, (1...content.count).contains(written),
              let plist = try? PropertyListSerialization.propertyList(from: content.prefix(written), format: nil)
                  as? [String: Any],
              (plist["UUID"] as? String).flatMap(UUID.init(uuidString:)) == uuid,
              plist["TeamIdentifier"] as? [String] == [teamID.rawValue] else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
        }
        let profileID = try ProfileID(digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: cms))))
        guard profile.profileID.map({ $0 == profileID }) ?? true else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
        }
        self.scope = scope
        self.resource = profile.key
        self.inventoryRevision = revision
        self.profileUUID = uuid
        self.profileID = profileID
        self.cms = cms
        self.deadline = deadline
    }

    var description: String { "ManualProfileDownload(<redacted>)" }
    var debugDescription: String { description }
}

/// The M05 manual flow shares the exact Portal mutation admission and M17 journal
/// used by automated provisioning. A list is an observation for presentation.
struct ManualProfilePortalCrud: Sendable {
    struct Inventory: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let scope: AccountTeamScope
        let revision: PortalSnapshotRevision
        let profiles: [PortalProfileDescriptor]

        fileprivate init(scope: AccountTeamScope, revision: PortalSnapshotRevision, profiles: [PortalProfileDescriptor]) {
            self.scope = scope
            self.revision = revision
            self.profiles = profiles
        }

        var description: String { "ManualProfileInventory(<redacted>)" }
        var debugDescription: String { description }
    }

    struct Change: Sendable {
        let command: PortalCommand
        let effect: EffectIntent
    }

    enum DeleteOutcome: Sendable {
        case receipt(PortalReceipt)
        case failed(Failure)
        case notAttempted(Failure)
    }

    struct DeleteResult: Sendable {
        let key: PortalResourceKey
        let outcome: DeleteOutcome
    }

    let portal: any ManualProfilePortal
    let clock: any MonotonicClock

    func list(session: SessionLease, deadline: MonotonicDeadline) async throws -> Inventory {
        let scope = session.scope
        var page = try PortalPageRequest(limit: UInt16(PortalPageRequest.maximumPageSize))
        var revision: PortalSnapshotRevision?
        var profiles: [PortalProfileDescriptor] = []
        var keys = Set<PortalResourceKey>()
        for _ in 0..<1_024 {
            let query = try PortalQuery(scope: scope, kind: .profile, page: page, deadline: deadline)
            try query.validate(session: session, at: clock.now())
            let result = try await portal.resources(query, session: session)
            try result.validate(query: query, session: session, at: clock.now())
            guard revision == nil || revision == result.revision else {
                throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
            }
            revision = result.revision
            for resource in result.resources {
                guard case .profile(let profile) = resource, keys.insert(profile.key).inserted else {
                    throw PortalTransportFailure.make(.integrityFailure, scope: scope.scope)
                }
                profiles.append(profile)
            }
            guard let next = result.nextPage else {
                let inventory = Inventory(scope: scope, revision: result.revision, profiles: profiles)
                try await portal.requireCurrentProfileInventory(inventory, session: session, deadline: deadline)
                return inventory
            }
            page = next
        }
        throw PortalTransportFailure.make(.unavailable, scope: scope.scope)
    }

    func download(_ key: PortalResourceKey, from inventory: Inventory, session: SessionLease,
                  deadline: MonotonicDeadline) async throws -> ManualProfileDownload {
        guard inventory.scope == session.scope, let profile = inventory.profiles.first(where: { $0.key == key }) else {
            throw PortalTransportFailure.make(.staleGeneration, scope: session.scope.scope)
        }
        return try await portal.downloadExistingProfile(profile, revision: inventory.revision,
                                                       session: session, deadline: deadline)
    }

    func apply(_ change: Change, session: SessionLease) async throws -> PortalReceipt {
        let command = change.command
        switch (command.mutation, command.observedPolicy) {
        case (.createProfile, .create), (.updateProfile, .edit), (.removeProfile, .edit):
            break
        default:
            throw PortalTransportFailure.make(.invalidInput, scope: command.scope.scope)
        }
        try command.validateFrozenBindings(session: session, effect: change.effect, at: clock.now())
        return try await portal.mutate(command, session: session, effect: change.effect)
    }

    /// The caller supplies one exact effect for each profile in a complete scoped
    /// inventory. Each item keeps its receipt. A failure on one independent row
    /// leaves the remaining grants subject to the same current admission checks.
    func deleteAll(_ changes: [Change], from inventory: Inventory, readSession: SessionLease,
                   mutationSession: SessionLease, deadline: MonotonicDeadline) async throws -> [DeleteResult] {
        let scope = inventory.scope
        guard scope == readSession.scope, scope == mutationSession.scope else {
            throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
        }
        guard changes.count == inventory.profiles.count,
              deadline.instant <= mutationSession.deadline.instant else {
            throw PortalTransportFailure.make(.invalidInput, scope: scope.scope)
        }
        try mutationSession.validate(scope: scope, purpose: .portalMutation, at: clock.now())
        let expected = Set(inventory.profiles.map(\.key))
        var keys = Set<PortalResourceKey>()
        var effects = Set<EffectID>()
        for change in changes {
            guard case .removeProfile(let key) = change.command.mutation, change.command.observedPolicy == .edit,
                  expected.contains(key), keys.insert(key).inserted, effects.insert(change.effect.effectID).inserted,
                  change.effect.deadline.instant <= deadline.instant else {
                throw PortalTransportFailure.make(.invalidInput, scope: scope.scope)
            }
            try change.command.validateFrozenBindings(session: mutationSession, effect: change.effect, at: clock.now())
        }
        try await portal.requireCurrentProfileInventory(inventory, session: readSession, deadline: deadline)

        var output: [DeleteResult] = []
        var stopped: Failure?
        for change in changes {
            let outcome: DeleteOutcome
            if let stopped {
                outcome = .notAttempted(stopped)
            } else {
                do {
                    outcome = .receipt(try await apply(change, session: mutationSession))
                } catch {
                    let failure = error as? Failure ?? PortalTransportFailure.make(
                        error is CancellationError ? .cancelled : .persistenceFailure, scope: scope.scope)
                    outcome = .failed(failure)
                    if [.cancelled, .deadlineExceeded, .staleGeneration].contains(failure.code) { stopped = failure }
                }
            }
            output.append(DeleteResult(key: change.command.resourceKeys[0], outcome: outcome))
        }
        return output
    }
}
