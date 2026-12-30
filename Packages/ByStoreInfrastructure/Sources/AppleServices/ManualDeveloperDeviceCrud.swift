@_spi(PortalTransport) import ByStoreDomain

/// Manual M05 operations share the scoped registration, consent and journal
/// authorities. A Portal row is independent of the current paired target.
struct ManualDeveloperDeviceCrud: Sendable {
    let registration: DeviceRegistration

    func list(page: PortalPageRequest, session: SessionLease,
              deadline: MonotonicDeadline) async throws -> PortalSnapshot {
        let query = try PortalQuery(scope: session.scope, kind: .device, page: page, deadline: deadline)
        try query.validate(session: session, at: registration.clock.now())
        let snapshot = try await registration.portal.resources(query, session: session)
        try snapshot.validate(query: query, session: session, at: registration.clock.now())
        return snapshot
    }

    func register(_ request: DeviceRegistration.Request, create: DeviceRegistration.Create? = nil,
                  decide: (@Sendable (DecisionRequest, Failure) async throws -> DecisionAnswer)? = nil)
    async throws -> DeviceRegistration.Result {
        try await registration.registerCurrentDevice(request, create: create, decide: decide)
    }

    func apply(_ command: PortalCommand, effect: EffectIntent, session: SessionLease) async throws -> PortalReceipt {
        switch (command.mutation, command.observedPolicy) {
        case (.updateDevice(_, nil, .some), .edit), (.disableDevice, .edit), (.removeDevice, .edit):
            try command.validateFrozenBindings(session: session, effect: effect, at: registration.clock.now())
            let receipt = try await registration.portal.mutate(command, session: session, effect: effect)
            let bound = try PortalReceipt(command: command, effect: effect, effectReceipt: receipt.effectReceipt,
                resourceResults: receipt.resourceResults)
            guard receipt == bound else {
                throw PortalTransportFailure.make(.staleGeneration, scope: command.scope.scope)
            }
            return receipt
        default:
            throw PortalTransportFailure.make(.invalidInput, scope: command.scope.scope)
        }
    }
}
