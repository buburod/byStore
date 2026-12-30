import ByStoreDomain
import Foundation

/// Resolves a single frozen M07 target. M05 admits and records any Portal mutation.
public struct AppIdCreationAndReuse: Sendable {
    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let provisioning: ProvisionPlan
        public let identifiers: BundleIdentifierCustomization.Plan
        public let operation: OperationPlan
        public let target: BundleRelativePath
        public let applicationName: PortalDisplayName?
        public let extensionName: PortalDisplayName?

        public init(provisioning: ProvisionPlan, identifiers: BundleIdentifierCustomization.Plan, operation: OperationPlan,
                    target: BundleRelativePath, applicationName: PortalDisplayName?, extensionName: PortalDisplayName? = nil) {
            self.provisioning = provisioning
            self.identifiers = identifiers
            self.operation = operation
            self.target = target
            self.applicationName = applicationName
            self.extensionName = extensionName
        }

        public var description: String { "AppIdCreationAndReuse.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The caller supplies the observed, operation-bound command from the existing M05 admission path.
    public struct Registration: Sendable {
        public let command: PortalCommand
        public let intent: EffectIntent
        public let session: SessionLease

        public init(command: PortalCommand, intent: EffectIntent, session: SessionLease) {
            self.command = command
            self.intent = intent
            self.session = session
        }
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case localProfileSelected(ProfileSource)
        case registrationNeeded(PortalResourceKey, PortalDisplayName)
        case reused(PortalAppIDDescriptor)
        case registered(PortalAppIDDescriptor, PortalReceipt)
        case recoveryRequired(PortalReceipt, Failure?)

        public var description: String { "AppIdCreationAndReuse.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let requireCurrent: @Sendable (OperationPlan, BundleAuthorizationPlan, SessionLease) async throws -> Void

    public init(portal: any PortalPort, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                requireCurrent: @escaping @Sendable (OperationPlan, BundleAuthorizationPlan, SessionLease) async throws -> Void) {
        self.portal = portal
        self.clock = clock
        self.wallTime = wallTime
        self.requireCurrent = requireCurrent
    }

    public func resolve(_ request: Request, session: SessionLease, readSession: SessionLease? = nil,
                        registration: Registration? = nil) async throws -> Result {
        let authorization = request.provisioning.authorization
        let context = request.operation.context
        guard context.scope == authorization.scope.scope,
              context.generations.account == authorization.scope.generations.account,
              context.generations.session == authorization.scope.generations.session,
              context.generations.team == authorization.scope.generations.team,
              context.planDigests.profile.map({ $0 == authorization.planRevision }) ?? true,
              context == request.identifiers.stage.context, request.identifiers.stage.operation == authorization.operation,
              request.operation.operationID == authorization.operation.operationID,
              authorization.operation.requestID.map({ $0 == request.operation.requestID }) ?? true,
              authorization.deadline.instant <= request.operation.deadline.instant,
              authorization.targets == request.identifiers.targets,
              authorization.portalSnapshots.first(where: { $0.kind == .appID })
                  .map({ $0.revision == request.identifiers.portalRevision }) ?? true,
              let source = request.provisioning.profileSources.first(where: { $0.targetPath == request.target }),
              let rewrite = request.identifiers.rewrites.first(where: { $0.target.path == request.target }),
              let teamID = authorization.scope.teamID, let accountGeneration = authorization.scope.generations.account else {
            throw failure(.staleGeneration, request)
        }
        try await validate(request, session: session, purpose: .provisioning, scope: authorization.scope)
        if source.source != .acquireNew {
            guard registration == nil else { throw failure(.invalidInput, request) }
            // A selected local profile still needs the existing M07 authorization check.
            return .localProfileSelected(source.source)
        }
        let team = AccountTeamKey(accountID: authorization.scope.accountID, appleTeamID: teamID)
        let portalScope = try AccountTeamScope(installationID: authorization.scope.installationID,
            accountID: team.accountID, accountGeneration: accountGeneration,
            sessionGeneration: authorization.scope.generations.session,
            teamID: teamID, teamGeneration: authorization.scope.generations.team)
        guard let readSession, readSession.reference == session.reference else {
            throw failure(.invalidInput, request)
        }
        try check(request, session: readSession, purpose: .portalRead, scope: portalScope)
        let bundleID = try PortalBundleIdentifier(rawValue: rewrite.target.effectiveBundleID.rawValue)

        if let registration {
            guard rewrite.reusablePortalID == nil else { throw failure(.conflictingIdentity, request) }
            return try await perform(registration, request: request, rewrite: rewrite, bundleID: bundleID,
                                     readSession: readSession, scope: portalScope, team: team)
        }
        let observed = try await find(bundleID, request: request, session: readSession, scope: portalScope)
        if let planned = rewrite.reusablePortalID {
            guard let observed, observed.key == planned else { throw failure(.staleGeneration, request) }
            return .reused(observed)
        }
        guard observed == nil else { throw failure(.staleGeneration, request) }
        return .registrationNeeded(try PortalResourceKey(accountTeam: team, kind: .appID, resourceID: bundleID.rawValue),
                                   try name(request, for: rewrite.target, bundleID: bundleID))
    }

    private func perform(_ registration: Registration, request: Request, rewrite: BundleIdentifierCustomization.Rewrite,
                         bundleID: PortalBundleIdentifier, readSession: SessionLease,
                         scope: AccountTeamScope, team: AccountTeamKey) async throws -> Result {
        let command = registration.command
        let effect = registration.intent
        let key = try PortalResourceKey(accountTeam: team, kind: .appID, resourceID: bundleID.rawValue)
        let displayName = try name(request, for: rewrite.target, bundleID: bundleID)
        guard command.mutation == .registerAppID(key: key, bundleID: bundleID, name: displayName, capabilities: []),
              command.observedPolicy == .create, command.scope == scope,
              command.operation == request.provisioning.authorization.operation,
              registration.session.reference == readSession.reference,
              effect.planVersion == request.operation.version,
              effect.deadline.instant <= request.provisioning.authorization.deadline.instant else {
            throw failure(.invalidInput, request)
        }
        try await validate(request, session: registration.session, purpose: .portalMutation, scope: scope)
        // M05 checks the current quota and absence and reopens any receipt for this exact effect.
        let receipt = try await portal.mutate(command, session: registration.session, effect: effect)
        guard receipt.operation == command.operation, receipt.effectID == effect.effectID, receipt.scope == scope else {
            throw failure(.integrityFailure, request)
        }
        guard receipt.certainty == .confirmed else { return .recoveryRequired(receipt, nil) }
        do {
            guard receipt.resourceResults.count == 1, let result = receipt.resourceResults.first,
                  result.key == key, case .present = result.state, let created = result.createdResource,
                  let observed = try await find(bundleID, request: request, session: readSession, scope: scope),
                  observed.key == created else { throw failure(.integrityFailure, request) }
            return .registered(observed, receipt)
        } catch {
            // A failed observation leaves the durable M05 effect available for reconciliation.
            let issue = error as? Failure ?? failure(error is CancellationError ? .cancelled : .unavailable, request)
            return .recoveryRequired(receipt, issue)
        }
    }

    private func find(_ identifier: PortalBundleIdentifier, request: Request, session: SessionLease,
                      scope: AccountTeamScope) async throws -> PortalAppIDDescriptor? {
        var next = try PortalPageRequest(limit: UInt16(PortalPageRequest.maximumPageSize))
        var anchor: (PortalSnapshotRevision, Date)?
        var keys = Set<PortalResourceKey>()
        var identifiers = Set<String>()
        var found: PortalAppIDDescriptor?
        for _ in 0..<1_024 {
            let query = try PortalQuery(scope: scope, kind: .appID, page: next,
                                        deadline: request.provisioning.authorization.deadline)
            try await validate(request, session: session, purpose: .portalRead, scope: scope)
            let page = try await portal.resources(query, session: session)
            try await validate(request, session: session, purpose: .portalRead, scope: scope)
            try page.validate(query: query, session: session, at: clock.now())
            if let anchor {
                guard page.revision == anchor.0, page.fetchedAt == anchor.1 else { throw failure(.staleGeneration, request) }
            } else {
                anchor = (page.revision, page.fetchedAt)
            }
            for item in page.resources {
                guard case .appID(let app) = item, keys.insert(app.key).inserted,
                      identifiers.insert(app.bundleIdentifier.rawValue.lowercased()).inserted else {
                    throw failure(.conflictingIdentity, request)
                }
                if app.bundleIdentifier.rawValue.caseInsensitiveCompare(identifier.rawValue) == .orderedSame {
                    // Changing spelling would alter the effective identifier already bound into the signing plan.
                    guard app.bundleIdentifier == identifier else { throw failure(.conflictingIdentity, request) }
                    found = app
                }
            }
            guard let continuation = page.nextPage else { return found }
            next = continuation
        }
        throw failure(.unavailable, request)
    }

    private func validate(_ request: Request, session: SessionLease, purpose: ApplePurpose,
                          scope: AccountTeamScope) async throws {
        try check(request, session: session, purpose: purpose, scope: scope)
        try await requireCurrent(request.operation, request.provisioning.authorization, session)
        try check(request, session: session, purpose: purpose, scope: scope)
    }

    private func check(_ request: Request, session: SessionLease, purpose: ApplePurpose, scope: AccountTeamScope) throws {
        let authorization = request.provisioning.authorization
        let now = clock.now()
        let date = wallTime()
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !authorization.deadline.isExpired(at: now), !request.operation.context.isExpired(at: date) else {
            throw failure(.deadlineExceeded, request)
        }
        guard authorization.deadline.instant <= session.deadline.instant else { throw failure(.invalidInput, request) }
        try session.validate(scope: scope, purpose: purpose, at: now)
        try request.identifiers.stage.validate(operation: authorization.operation, context: request.operation.context, at: now)
        try authorization.identity.validate(context: request.operation.context)
        try authorization.identityReport.validate(selection: authorization.identity, policy: authorization.identity.policy, at: date)
    }

    private func name(_ request: Request, for target: BundleTarget, bundleID: PortalBundleIdentifier) throws -> PortalDisplayName {
        let names = target.kind == .appExtension ? [request.applicationName, request.extensionName] : [request.applicationName]
        let label = names.compactMap { $0?.rawValue }.joined(separator: " ")
        func sanitized(_ text: String) -> String {
            let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
            let ascii = latin.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? latin
            let words = ascii.unicodeScalars.split { scalar in
                switch scalar.value {
                case 48...57, 65...90, 97...122: false
                default: true
                }
            }
            let joined = words.map { String(String.UnicodeScalarView($0)) }.joined(separator: " ")
            return String(joined.prefix(50)).trimmingCharacters(in: .whitespaces)
        }
        let preferred = sanitized(label)
        return try PortalDisplayName(rawValue: preferred.isEmpty ? sanitized(bundleID.rawValue) : preferred)
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        let operation = request.provisioning.authorization.operation
        return Failure(classification: .init(domain: .authorization, code: code, phase: .validating,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: request.operation.context.scope)
    }
}
