import Foundation
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain

/// Carries the M10 evidence into the existing M05/M17 handoff.
struct SelectedRegistrationDevice: Sendable {
    let context: DeviceRequestContext
    let peer: PairingPeerBinding
}

/// Durable device binding for the existing Portal mutation receipt. The UDID
/// and pairing information stay in the authenticated device boundary.
struct PortalRegistrationBinding: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let scope: Scope
    let generations: ContextGenerations
    let peerDigest: String

    var description: String { "PortalRegistrationBinding(<redacted>)" }
    var debugDescription: String { description }

    func isBound(to portal: Scope) -> Bool {
        scope.isDeviceOwnerScope(installation: portal.installationID) && generations.isDeviceOwnerGeneration
            && generations.pairing != nil && PrivatePersistenceKey.isFingerprint(peerDigest)
    }
}

protocol DeviceRegistrationPortal: PortalPort {
    func registerDevice(_ command: PortalCommand, session: SessionLease, effect: EffectIntent,
                        device: SelectedRegistrationDevice) async throws -> PortalReceipt
}

/// M05 consumes an authenticated M10 peer and a purpose-specific M03 session.
struct DeviceRegistration: Sendable {
    struct Request: Sendable {
        let device: DeviceRequestContext
        let session: SessionLease
        let name: PortalDisplayName

        func context() throws -> M05RegistrationContext {
            let portal = session.scope
            guard let teamID = portal.teamID, let account = portal.generations.account,
                  let team = portal.generations.team, let deviceID = device.scope.deviceID,
                  let generation = device.generations.device, device.generations.pairing != nil,
                  device.scope.installationID == portal.installationID,
                  device.scope.accountID == nil, device.scope.teamID == nil,
                  device.scope.sourceID == nil, device.scope.appID == nil,
                  portal.scope.deviceID == nil, portal.scope.appID == nil, portal.scope.sourceID == nil,
                  device.deadline.instant <= session.deadline.instant else {
                throw PortalTransportFailure.make(.invalidInput, scope: portal.scope)
            }
            return try M05RegistrationContext(scope: Scope(installationID: portal.installationID,
                accountID: portal.accountID, teamID: teamID, deviceID: deviceID),
                accountGeneration: account, teamGeneration: team, deviceGeneration: generation)
        }
    }

    struct Create: Sendable {
        let command: PortalCommand
        let intent: EffectIntent
        let session: SessionLease
    }

    enum Result: Sendable {
        case reused(PortalDeviceDescriptor)
        case registrationNeeded
        case registered(PortalDeviceDescriptor, PortalReceipt)
        case skipped
        case recoveryRequired(PortalReceipt, Failure?)
    }

    let portal: any DeviceRegistrationPortal
    let store: PrivateStore
    let clock: any MonotonicClock
    let verifiedDevice: @Sendable (DeviceRequestContext) async throws -> DeviceIdentitySnapshot
    let requireCurrent: @Sendable (DeviceRequestContext, SessionLease) async throws -> Void

    /// The persisted bit is reconstructible metadata. Every operation below reads the live Portal.
    func cachedState(_ request: Request) async throws -> M05DeviceRegistrationState {
        let context = try request.context()
        try await validate(request)
        let record = try await store.read(owner: .portal, key: .portalRegistration(context),
            scope: context.scope, generations: context.registrationGenerations)
        try await validate(request)
        guard let record else { return M05DeviceRegistrationState(context: context) }
        guard case .portalRegistration(let state) = record else {
            throw PortalTransportFailure.make(.integrityFailure, scope: context.scope)
        }
        try state.validateBinding(against: context)
        return state
    }

    /// The caller can supply a fresh operation-bound create after M05 has reported absence.
    /// Retry grants a bounded fresh observation. It never grants a second mutation.
    func registerCurrentDevice(_ request: Request, create: Create? = nil,
        decide: (@Sendable (DecisionRequest, Failure) async throws -> DecisionAnswer)? = nil
    ) async throws -> Result {
        let context = try request.context()
        try await validate(request)
        let expected = try await store.revision(for: context.scope, generations: context.registrationGenerations)
        for observation in 0...1 {
            let authenticated: DeviceIdentitySnapshot
            let identifier: PortalDeviceIdentifier
            let existing: PortalDeviceDescriptor?
            do {
                try await validate(request)
                authenticated = try await verifiedDevice(request.device)
                try await validate(request)
                guard authenticated.peer.deviceID == request.device.scope.deviceID else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: context.scope)
                }
                identifier = try PortalDeviceIdentifier(rawValue: authenticated.peer.liveIdentifier.rawValue)
                existing = try await find(identifier, request: request)
            } catch {
                let failure = Self.redacted(error, scope: context.scope)
                guard let decide, ![.cancelled, .deadlineExceeded, .staleGeneration, .invalidInput,
                    .integrityFailure].contains(failure.code) else { throw failure }
                let op = request.device.operation
                let question = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: op.operationID,
                    attemptID: op.attemptID, generations: request.device.generations,
                    deadline: request.device.deadline,
                    choices: observation == 0 ? [.retry, .skip, .cancelOperation] : [.skip, .cancelOperation])
                let answer = try await decide(question, failure)
                try await validate(request)
                let binding = DecisionValidationContext(operationID: op.operationID, attemptID: op.attemptID,
                    generations: request.device.generations)
                switch try? question.validate(answer, in: binding, at: clock.now()) {
                case .retry: continue
                case .skip: return .skipped
                case .cancelOperation: throw PortalTransportFailure.make(.cancelled, scope: context.scope)
                default: throw PortalTransportFailure.make(.staleGeneration, scope: context.scope)
                }
            }

            if let existing {
                try await remember(request, peer: authenticated.peer, context: context, expected: expected)
                return .reused(existing)
            }
            guard let create else { return .registrationNeeded }
            return try await perform(create, for: identifier, peer: authenticated.peer,
                                     request: request, context: context, expected: expected)
        }
        throw PortalTransportFailure.make(.invariantViolation, scope: context.scope)
    }

    private func perform(_ create: Create, for identifier: PortalDeviceIdentifier, peer: PairingPeerBinding, request: Request,
                         context: M05RegistrationContext, expected: StoreRevision) async throws -> Result {
        guard case .registerDevice(let key, let requestedDevice, let name) = create.command.mutation,
              requestedDevice == identifier, name == request.name, key.resourceID.rawValue == identifier.rawValue,
              create.command.scope == request.session.scope, create.command.operation == request.device.operation,
              create.command.observedPolicy == .create, create.session.leaseID != request.session.leaseID,
              create.session.reference == request.session.reference,
              create.intent.deadline.instant <= request.device.deadline.instant else {
            throw PortalTransportFailure.make(.invalidInput, scope: context.scope)
        }
        try await requireCurrent(request.device, create.session)
        try await validate(request)
        try create.command.validateFrozenBindings(session: create.session, effect: create.intent, at: clock.now())
        let receipt = try await portal.registerDevice(create.command, session: create.session, effect: create.intent,
            device: SelectedRegistrationDevice(context: request.device, peer: peer))
        guard receipt.operation == create.command.operation, receipt.effectID == create.intent.effectID,
              receipt.scope == create.command.scope else {
            throw PortalTransportFailure.make(.integrityFailure, scope: context.scope)
        }
        guard receipt.certainty == .confirmed else { return .recoveryRequired(receipt, nil) }
        do {
            try await validate(request)
            guard receipt.resourceResults.count == 1,
                  let result = receipt.resourceResults.first, result.key == key, case .present = result.state,
                  let serverKey = result.createdResource,
                  let observed = try await find(identifier, request: request), observed.key == serverKey else {
                throw PortalTransportFailure.make(.integrityFailure, scope: context.scope)
            }
            try await remember(request, peer: peer, context: context, expected: expected)
            return .registered(observed, receipt)
        } catch {
            // The original durable receipt still owns the effect. Do not retry the create
            // if observation or scoped metadata publication was interrupted.
            return .recoveryRequired(receipt, Self.redacted(error, scope: context.scope))
        }
    }

    private func find(_ identifier: PortalDeviceIdentifier, request: Request) async throws -> PortalDeviceDescriptor? {
        var next = try PortalPageRequest(limit: UInt16(PortalPageRequest.maximumPageSize))
        var anchor: (PortalSnapshotRevision, Date)?
        var seen = Set<PortalResourceKey>()
        var match: PortalDeviceDescriptor?
        for _ in 0..<1_024 {
            let query = try PortalQuery(scope: request.session.scope, kind: .device, page: next,
                deadline: request.device.deadline)
            try await validate(request)
            let page = try await portal.resources(query, session: request.session)
            try await validate(request)
            try page.validate(query: query, session: request.session, at: clock.now())
            if let anchor {
                guard page.revision == anchor.0, page.fetchedAt == anchor.1 else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: query.scope.scope)
                }
            } else {
                anchor = (page.revision, page.fetchedAt)
            }
            for resource in page.resources {
                guard case .device(let device) = resource, seen.insert(device.key).inserted else {
                    throw PortalTransportFailure.make(.integrityFailure, scope: query.scope.scope)
                }
                guard device.identifier.namesSameDevice(as: identifier) else { continue }
                guard match == nil else {
                    throw PortalTransportFailure.make(.integrityFailure, scope: query.scope.scope)
                }
                match = device
            }
            guard let continuation = page.nextPage else {
                if match?.status == .disabled {
                    throw PortalTransportFailure.make(.unavailable, scope: query.scope.scope)
                }
                return match
            }
            next = continuation
        }
        throw PortalTransportFailure.make(.unavailable, scope: request.session.scope.scope)
    }

    private func remember(_ request: Request, peer: PairingPeerBinding,
                          context: M05RegistrationContext, expected: StoreRevision) async throws {
        try await validate(request)
        let state = M05DeviceRegistrationState(context: context, cachedRegistrationHint: true)
        try await store.commitPortalRegistration(state, device: SelectedRegistrationDevice(context: request.device, peer: peer),
            session: request.session, expectedRevision: expected)
        try await validate(request)
    }

    private func validate(_ request: Request) async throws {
        try validateLease(request)
        try await requireCurrent(request.device, request.session)
        try validateLease(request)
    }

    private func validateLease(_ request: Request) throws {
        let now = clock.now()
        let device = request.device
        try device.validate(currentScope: device.scope, currentGenerations: device.generations, at: now)
        try request.session.validate(scope: request.session.scope, purpose: .portalRead, at: now)
    }

    private static func redacted(_ error: any Error, scope: Scope) -> Failure {
        if let failure = error as? Failure { return failure }
        return PortalTransportFailure.make(error is CancellationError ? .cancelled : .unavailable, scope: scope)
    }
}

extension PortalDeviceIdentifier {
    // The pinned SideStore registration flow compares device identifiers case-insensitively.
    func namesSameDevice(as other: Self) -> Bool {
        rawValue.caseInsensitiveCompare(other.rawValue) == .orderedSame
    }
}

extension M05RegistrationContext {
    var registrationGenerations: ContextGenerations {
        ContextGenerations(account: accountGeneration, team: teamGeneration, device: deviceGeneration)
    }
}
