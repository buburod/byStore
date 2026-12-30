import ByStoreDomain

/// M05 manual resource operations. Portal groups do not grant an app access to
/// a local shared container.
struct ManualAppGroupManagement: Sendable {
    let portal: any PortalPort

    func list(page: PortalPageRequest, session: SessionLease, deadline: MonotonicDeadline) async throws -> PortalSnapshot {
        let query = try PortalQuery(scope: session.scope, kind: .appGroup, page: page, deadline: deadline)
        return try await portal.resources(query, session: session)
    }

    /// The manual editor changes a display name and preserves the identifier.
    /// The existing mutation path binds scope, observations, consent and receipt.
    func apply(_ command: PortalCommand, effect: EffectIntent, session: SessionLease) async throws -> PortalReceipt {
        switch (command.mutation, command.observedPolicy) {
        case (.createAppGroup, .create), (.updateAppGroup(_, nil, .some), .edit), (.removeAppGroup, .edit):
            return try await portal.mutate(command, session: session, effect: effect)
        default:
            throw PortalTransportFailure.make(.invalidInput, scope: command.scope.scope)
        }
    }
}
