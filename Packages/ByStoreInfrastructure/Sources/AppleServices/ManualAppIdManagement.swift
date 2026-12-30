import Foundation
import ByStoreDomain

/// M05 publishes one complete, scoped App ID inventory and uses the existing
/// effect admission path for explicitly selected manual changes.
struct ManualAppIdManagement: Sendable {
    enum DeletionImpact: Sendable {
        case freeAccountReservation
        case paidAccountRemoval
    }

    struct Inventory: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        struct Item: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
            let descriptor: PortalAppIDDescriptor
            let expiresAt: Date?

            var description: String { "ManualAppIdInventory.Item(<redacted>)" }
            var debugDescription: String { description }
        }

        let scope: AccountTeamScope
        let revision: PortalSnapshotRevision
        let observedAt: Date
        let items: [Item]

        var registeredCount: Int { items.count }
        var description: String { "ManualAppIdInventory(<redacted>)" }
        var debugDescription: String { description }
    }

    let portal: SideSignPortalAdapter

    func list(session: SessionLease, deadline: MonotonicDeadline) async throws -> Inventory {
        try await portal.manualAppIdInventory(session, deadline: deadline)
    }

    func apply(_ command: PortalCommand, effect: EffectIntent, session: SessionLease) async throws -> PortalReceipt {
        switch (command.mutation, command.observedPolicy) {
        case (.registerAppID, .create), (.removeAppID, .edit),
             (.associateAppGroup, .relationship), (.dissociateAppGroup, .relationship):
            return try await portal.mutate(command, session: session, effect: effect)
        default:
            throw PortalTransportFailure.make(.invalidInput, scope: command.scope.scope)
        }
    }
}
