import ByStoreDomain
import Foundation

/// M07 selects exact capability requests. M05 owns authorization, dispatch and reconciliation.
public struct EntitlementCapabilityRegistration: Sendable {
    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let provisioning: ProvisionPlan
        public let operation: OperationPlan
        public let membership: TeamMembershipSnapshot
        public let target: BundleRelativePath

        public init(provisioning: ProvisionPlan, operation: OperationPlan, membership: TeamMembershipSnapshot,
                    target: BundleRelativePath) {
            self.provisioning = provisioning
            self.operation = operation
            self.membership = membership
            self.target = target
        }

        public var description: String { "EntitlementCapabilityRegistration.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The caller presents this exact change to M05 for its observed edit admission.
    public struct Change: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let original: PortalAppIDDescriptor
        public let mutation: PortalMutation
        fileprivate let request: Request
        fileprivate let reference: SessionReference
        fileprivate let expectedEnabled: Set<PortalCapabilityIdentifier>

        public var description: String { "EntitlementCapabilityRegistration.Change(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Preparation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case localProfileSelected(ProfileSource)
        case unchanged(PortalAppIDDescriptor)
        case changeNeeded(Change)

        public var description: String { "EntitlementCapabilityRegistration.Preparation(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case updated(PortalAppIDDescriptor, PortalReceipt)
        case recoveryRequired(PortalReceipt, Failure?)

        public var description: String { "EntitlementCapabilityRegistration.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let requireCurrent: @Sendable (Request, SessionLease) async throws -> Void

    public init(portal: any PortalPort, clock: any MonotonicClock, wallTime: @escaping @Sendable () -> Date,
                requireCurrent: @escaping @Sendable (Request, SessionLease) async throws -> Void) {
        self.portal = portal
        self.clock = clock
        self.wallTime = wallTime
        self.requireCurrent = requireCurrent
    }

    /// Selects one bundle's entitlements before its operation plan is frozen. A confirmed editor
    /// value replaces the source dictionary, including an explicit empty selection. Only the
    /// owning plan builder supplies the additional entitlements shared by the operation.
    public static func freezeTarget(
        _ target: BundleTarget, configuration: M07FrozenProvisioningConfiguration,
        membership: TeamMembershipSnapshot, approvedCustomization: ProvisioningEntitlements?,
        additionalEntitlements: ProvisioningEntitlements
    ) throws -> BundleTarget {
        let context = configuration.context
        guard context.scope.accountID == membership.reference.accountTeam.accountID,
              context.scope.teamID == membership.reference.accountTeam.appleTeamID,
              context.generations.team != nil else {
            throw failure(.staleGeneration, operation: context.operationID, scope: context.scope)
        }
        let customization = configuration.global.requestedEntitlementCustomization
        guard customization || approvedCustomization == nil else {
            throw failure(.invalidInput, operation: context.operationID, scope: context.scope)
        }
        let saved = customization ? configuration.application.entitlementOverrides?.first {
            $0.bundleIdentifier == target.effectiveBundleID
        }?.requestedEntitlements : nil
        let selected = approvedCustomization ?? saved ?? target.entitlements
        var entries = Dictionary(uniqueKeysWithValues: selected.entries.map { ($0.key, $0) })
        for entry in additionalEntitlements.entries { entries[entry.key] = entry }
        let entitlements = try ProvisioningEntitlements(entries: Array(entries.values))
        return try BundleTarget(path: target.path, kind: target.kind, parentPath: target.parentPath,
            originalBundleID: target.originalBundleID, effectiveBundleID: target.effectiveBundleID,
            capabilities: settings(for: entitlements, program: membership.program, operation: context.operationID, scope: context.scope),
            appGroups: target.appGroups, entitlements: entitlements)
    }

    public func prepare(_ request: Request, session: SessionLease,
                        readSession: SessionLease? = nil, appID: PortalResourceKey? = nil) async throws -> Preparation {
        let authorization = request.provisioning.authorization
        let context = request.operation.context
        let scope = authorization.scope
        let team = request.membership.reference.accountTeam
        guard context.scope == scope.scope, context.generations == scope.generations,
              scope.accountID == team.accountID, scope.teamID == team.appleTeamID,
              request.operation.operationID == authorization.operation.operationID,
              request.operation.parentOperationID == authorization.operation.parentOperationID,
              authorization.operation.requestID.map({ $0 == request.operation.requestID }) ?? true,
              context.planDigests.profile == authorization.planRevision,
              authorization.deadline.instant <= request.operation.deadline.instant,
              let source = request.provisioning.profileSources.first(where: { $0.targetPath == request.target }),
              let target = authorization.targets.first(where: { $0.path == request.target }) else {
            throw failure(.staleGeneration, request)
        }
        try await validate(request, session: session, purpose: .provisioning)
        guard target.capabilities == (try Self.settings(for: target.entitlements, program: request.membership.program,
                                                        operation: context.operationID, scope: context.scope)) else {
            throw failure(.invalidInput, request)
        }
        if source.source != .acquireNew {
            // Profile reuse still requires the separate M07 profile authorization checks.
            return .localProfileSelected(source.source)
        }
        guard let appID, appID.kind == .appID, appID.accountTeam == team,
              let readSession, readSession.reference == session.reference else {
            throw failure(.invalidInput, request)
        }
        let bundleID = try PortalBundleIdentifier(rawValue: target.effectiveBundleID.rawValue)
        let app = try await readApp(appID, expectedBundle: bundleID, request: request, session: readSession)
        let enabled = Set(app.capabilities.filter(\.enabled).map(\.identifier))
        let changes = target.capabilities.filter { enabled.contains($0.identifier) != $0.enabled }
        guard !changes.isEmpty else { return .unchanged(app) }
        var expected = enabled
        for change in changes {
            if change.enabled { expected.insert(change.identifier) }
            else { expected.remove(change.identifier) }
        }
        return .changeNeeded(Change(original: app, mutation: .updateAppID(key: app.key, name: nil, capabilities: changes),
                                    request: request, reference: session.reference, expectedEnabled: expected))
    }

    /// Uses the M05 owner's command for the exact change. A repeated effect is opened through its
    /// journal receipt. An uncertain or inconsistent observation cannot advance to signing.
    public func register(_ change: Change, command: PortalCommand, effect: EffectIntent,
                         session: SessionLease, readSession: SessionLease) async throws -> Result {
        let request = change.request
        let authorization = request.provisioning.authorization
        guard command.mutation == change.mutation, command.observedPolicy == .edit,
              command.scope == authorization.scope, command.operation == authorization.operation,
              session.reference == change.reference, readSession.reference == change.reference,
              effect.planVersion == request.operation.version,
              effect.deadline.instant <= authorization.deadline.instant else { throw failure(.invalidInput, request) }
        try check(request, session: readSession, purpose: .portalRead)
        try await validate(request, session: session, purpose: .portalMutation)
        let receipt = try await portal.mutate(command, session: session, effect: effect)
        guard receipt.operation == command.operation, receipt.effectID == effect.effectID, receipt.scope == command.scope else {
            throw failure(.integrityFailure, request)
        }
        guard receipt.certainty == .confirmed else { return .recoveryRequired(receipt, nil) }
        do {
            guard receipt.resourceResults.count == 1, let result = receipt.resourceResults.first,
                  result.key == change.original.key, case .present = result.state else {
                throw failure(.integrityFailure, request)
            }
            let app = try await readApp(change.original.key, expectedBundle: change.original.bundleIdentifier,
                                       request: request, session: readSession)
            guard app.recordID == change.original.recordID, app.displayName == change.original.displayName,
                  app.appGroupKeys == change.original.appGroupKeys,
                  Set(app.capabilities.filter(\.enabled).map(\.identifier)) == change.expectedEnabled else {
                throw failure(.integrityFailure, request)
            }
            return .updated(app, receipt)
        } catch {
            return .recoveryRequired(receipt, error as? Failure
                ?? failure(error is CancellationError ? .cancelled : .unavailable, request))
        }
    }

    private func readApp(_ key: PortalResourceKey, expectedBundle: PortalBundleIdentifier, request: Request,
                         session: SessionLease) async throws -> PortalAppIDDescriptor {
        let authorization = request.provisioning.authorization
        var page = try PortalPageRequest(limit: UInt16(PortalPageRequest.maximumPageSize))
        var anchor: (PortalSnapshotRevision, Date)?
        var match: PortalAppIDDescriptor?
        for _ in 0..<1_024 {
            let query = try PortalQuery(scope: authorization.scope, kind: .appID, page: page, deadline: authorization.deadline)
            try await validate(request, session: session, purpose: .portalRead)
            let snapshot = try await portal.resources(query, session: session)
            try await validate(request, session: session, purpose: .portalRead)
            try snapshot.validate(query: query, session: session, at: clock.now())
            guard snapshot.fetchedAt.timeIntervalSince1970.isFinite,
                  anchor.map({ $0.0 == snapshot.revision && $0.1 == snapshot.fetchedAt }) ?? true else {
                throw failure(.staleGeneration, request)
            }
            anchor = (snapshot.revision, snapshot.fetchedAt)
            for resource in snapshot.resources {
                guard case .appID(let app) = resource else { throw failure(.integrityFailure, request) }
                if app.key == key || app.bundleIdentifier.rawValue.caseInsensitiveCompare(expectedBundle.rawValue) == .orderedSame {
                    guard match == nil, app.key == key, app.bundleIdentifier == expectedBundle else {
                        throw failure(.conflictingIdentity, request)
                    }
                    match = app
                }
            }
            guard let next = snapshot.nextPage else {
                guard let match else { throw failure(.unavailable, request) }
                return match
            }
            page = next
        }
        throw failure(.unavailable, request)
    }

    private func validate(_ request: Request, session: SessionLease, purpose: ApplePurpose) async throws {
        try check(request, session: session, purpose: purpose)
        try await requireCurrent(request, session)
        try check(request, session: session, purpose: purpose)
    }

    private func check(_ request: Request, session: SessionLease, purpose: ApplePurpose) throws {
        let authorization = request.provisioning.authorization
        let now = clock.now()
        let date = wallTime()
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !authorization.deadline.isExpired(at: now), !request.operation.context.isExpired(at: date) else {
            throw failure(.deadlineExceeded, request)
        }
        guard authorization.deadline.instant <= session.deadline.instant else { throw failure(.invalidInput, request) }
        try session.validate(scope: authorization.scope, purpose: purpose, at: now)
        try authorization.identity.validate(context: request.operation.context)
        try authorization.identityReport.validate(selection: authorization.identity, policy: authorization.identity.policy, at: date)
    }

    // Exact entitlement-to-feature spellings from the pinned behavioral reference. Group membership
    // remains a separate M05 relationship operation. Unmapped entitlements remain in the profile check.
    private static let mappings: [(String, String)] = [
        ("inter-app-audio", "IAD53UNK2F"),
        ("com.apple.developer.associated-domains", "associatedDomains"),
        ("com.apple.developer.default-data-protection", "dataProtection"),
        ("com.apple.developer.siri", "siri"),
        ("com.apple.developer.in-app-payments", "applePay"),
        ("com.apple.developer.networking.vpn.api", "vpn"),
        ("com.apple.developer.networking.networkextension", "networkExtensions"),
        ("com.apple.developer.networking.multipath", "multipath"),
        ("com.apple.developer.networking.HotspotConfiguration", "hotspot"),
        ("com.apple.developer.nfc.readersession.formats", "nfc"),
        ("com.apple.developer.ClassKit-environment", "classKit"),
        ("com.apple.developer.authentication-services.autofill-credential-provider", "autoFillCredentialProvider"),
        ("com.apple.developer.networking.wifi-info", "accessWiFiInformation"),
        ("com.apple.external-accessory.wireless-configuration", "wirelessAccessoryConfiguration"),
        ("com.apple.developer.kernel.increased-memory-limit", "increasedMemoryLimit"),
        ("com.apple.developer.kernel.extended-virtual-addressing", "extendedVirtualAddressing"),
        ("com.apple.developer.kernel.increased-debugging-memory-limit", "increasedDebuggingMemoryLimit"),
        ("aps-environment", "push"),
        ("game-center", "gameCenter"),
        ("in-app-purchase", "inAppPurchase"),
    ]

    private static func settings(for entitlements: ProvisioningEntitlements, program: AppleDeveloperProgram,
                                 operation: OperationID, scope: Scope) throws -> [PortalCapabilitySetting] {
        let unsupported = failure(.unavailable, operation: operation, scope: scope, recovery: .chooseSupportedCapability)
        guard program != .unknown else { throw unsupported }
        var result = [PortalCapabilitySetting(identifier: try .init(rawValue: "APG3427HIY"), enabled: true)]
        for (entitlement, capability) in mappings {
            guard let value = entitlements.value(for: entitlement) else { continue }
            // The pinned feature selection disables only an explicit false Boolean.
            // A present array, including an empty one, still requests the feature.
            let enabled = value != .boolean(false)
            guard program == .paid || entitlement == "inter-app-audio" else {
                if enabled { throw unsupported }
                continue
            }
            result.append(.init(identifier: try .init(rawValue: capability), enabled: enabled))
        }
        return result.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        Self.failure(code, operation: request.operation.operationID, scope: request.operation.context.scope,
                     attempt: request.provisioning.authorization.operation.attemptID)
    }

    private static func failure(_ code: FailureCode, operation: OperationID, scope: Scope,
                                attempt: AttemptID? = nil, recovery: RecoveryAction = .none) -> Failure {
        Failure(classification: .init(domain: .authorization, code: code, phase: .validating,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: recovery),
            operationID: operation, attemptID: attempt, scope: scope)
    }
}
