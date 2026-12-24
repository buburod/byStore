import CryptoKit
import Darwin
import Dispatch
import Foundation
import ByStoreDomain

/// Only the installation route is admitted here. The nested URL is decoded once; it is
/// never treated as a local selection, another app route, or a callback credential.
struct DeepLinkInstallSource: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let url: URL
    let origin: String
    let usesHTTP: Bool
    let fingerprint: DownloadRequestFingerprint

    init(_ raw: String) throws {
        guard Self.validURLBytes(raw, limit: 8192),
              let outer = URLComponents(string: raw), outer.string == raw,
              outer.scheme?.lowercased() == "bystore",
              Self.authority(raw) == "install",
              outer.user == nil, outer.password == nil, outer.port == nil,
              outer.percentEncodedPath.isEmpty || outer.percentEncodedPath == "/",
              outer.fragment == nil,
              let items = outer.percentEncodedQueryItems, items.count == 1,
              items[0].name.lowercased() == "url",
              let inner = items[0].value?.removingPercentEncoding,
              Self.validURLBytes(inner, limit: 4096),
              var endpoint = URLComponents(string: inner), endpoint.string == inner,
              let scheme = endpoint.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = endpoint.percentEncodedHost?.lowercased(), Self.validHost(host),
              Self.hasExactAuthority(inner, host: host, port: endpoint.port),
              endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil,
              endpoint.port.map({ (1...65535).contains($0) }) ?? true else {
            throw deepLinkFailure(.invalidInput)
        }
        endpoint.scheme = scheme
        endpoint.percentEncodedHost = host
        if endpoint.port == (scheme == "https" ? 443 : 80) { endpoint.port = nil }
        if endpoint.percentEncodedPath.isEmpty { endpoint.percentEncodedPath = "/" }
        guard let url = endpoint.url, let normalized = endpoint.string, url.absoluteString == normalized else {
            throw deepLinkFailure(.invalidInput)
        }
        self.url = url
        usesHTTP = scheme == "http"
        origin = "\(scheme)://\(host)" + (endpoint.port.map { ":\($0)" } ?? "")
        fingerprint = DownloadRequestFingerprint(digest: try SHA256Digest(bytes: Data(SHA256.hash(data: Data(normalized.utf8)))))
    }

    private static func validURLBytes(_ raw: String, limit: Int) -> Bool {
        let bytes = Array(raw.utf8.prefix(limit + 1))
        guard !bytes.isEmpty, bytes.count <= limit,
              bytes.allSatisfy({ (33...126).contains($0) && $0 != 92 }) else { return false }
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) else { return false }
                let decoded = high * 16 + low
                guard decoded >= 32, decoded != 127, decoded != 92 else { return false }
                index += 2
            }
            index += 1
        }
        return true
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private static func validHost(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") {
            let address = String(host.dropFirst().dropLast())
            var parsed = in6_addr()
            return address.withCString { inet_pton(AF_INET6, $0, &parsed) == 1 }
        }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    private static func authority(_ url: String) -> String {
        guard let separator = url.range(of: "://") else { return "" }
        return url[separator.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }.lowercased()
    }

    private static func hasExactAuthority(_ url: String, host: String, port: Int?) -> Bool {
        let value = authority(url)
        guard value.hasPrefix(host) else { return false }
        let suffix = value.dropFirst(host.count)
        guard let port else { return suffix.isEmpty }
        return suffix.first == ":" && !suffix.dropFirst().isEmpty
            && suffix.dropFirst().utf8.allSatisfy { (48...57).contains($0) }
            && Int(suffix.dropFirst()) == port
    }

    var description: String { "DeepLinkInstallSource(<redacted>)" }
    var debugDescription: String { description }
}

/// Owner-supplied scope and settings. Observation is read-only and can also locate the
/// original submission by its request fingerprint after an application restart.
struct DeepLinkInstallAdmission: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    struct Existing: Equatable, Sendable, CustomStringConvertible {
        let fingerprint: DownloadRequestFingerprint
        let snapshot: OperationSnapshot
        var description: String { "DeepLinkInstallAdmission.Existing(<redacted>)" }
    }

    let context: InstalledAppsContext
    let platform: ReleasePlatformID
    let allowsHTTP: Bool
    let existing: Existing?

    var description: String { "DeepLinkInstallAdmission(<redacted>)" }
    var debugDescription: String { description }
}

struct DeepLinkInstallOwners: Sendable {
    let artifacts: any ArtifactsPort
    let applications: any AppManagementPort
    /// M11 supplies checked context and any prior association via its durable admission.
    /// The app does not open a second journal or treat a missing owner as an empty journal.
    let observeAdmission: @Sendable (DownloadRequestFingerprint, MonotonicDeadline) async throws -> DeepLinkInstallAdmission
}

enum DeepLinkInstallDisclosure: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case download(origin: String, usesHTTP: Bool)
    case install(bundle: OriginalBundleID, digestSuffix: String)

    var title: String {
        switch self {
        case .download: "Review linked download"
        case .install: "Confirm app installation"
        }
    }

    var approvalTitle: String {
        switch self {
        case .download: "Download for Review"
        case .install: "Submit Installation"
        }
    }

    var details: [String] {
        switch self {
        case .download(let origin, let usesHTTP):
            [origin, usesHTTP
                ? "This connection is unencrypted. Approve only if you expect this origin. The downloaded app will be reviewed separately."
                : "Download the linked archive for inspection. You will review the app before any installation is submitted."]
        case .install(let bundle, let digestSuffix):
            [bundle.rawValue, "Archive fingerprint ending in " + digestSuffix,
             "Submit this inspected app for installation on the current device."]
        }
    }

    var description: String { "DeepLinkInstallDisclosure(<redacted>)" }
    var debugDescription: String { description }
}

typealias DeepLinkInstallDecision = @Sendable (
    DecisionRequest, DeepLinkInstallDisclosure, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

@MainActor
final class DeepLinkInstallation {
    struct Ticket: Sendable {
        let route: UntrustedRoute
        fileprivate let source: DeepLinkInstallSource
        fileprivate let deadline: MonotonicDeadline
        fileprivate let scene: ScenePresentationID
    }

    /// Presentation cancellation stops only work that has not been handed to M11.
    final class Presentation {
        let scene: IdentityDecisionScene
        let validity = IdentityDecisionValidity()
        fileprivate(set) var submitted = false

        init(scene: IdentityDecisionScene) { self.scene = scene }
    }

    enum Progress: Equatable, Sendable {
        case submitted, recoveryRequired, observed(OperationState)

        var message: String {
            switch self {
            case .submitted: "The installation owner accepted the request. Check its status for the outcome."
            case .recoveryRequired: "The installation outcome needs verification. Check the original operation before trying again."
            case .observed(.succeeded): "The installation owner confirmed completion."
            case .observed(.failed): "The installation owner recorded a failure."
            case .observed(.cancelled): "The installation owner recorded cancellation."
            default: "The installation is still with the operation owner."
            }
        }
    }

    private struct Submission {
        let plan: OperationPlan
        let attempt: AttemptID
        let source: DownloadRequestFingerprint
        let artifact: ArtifactID?
        var cursor: EventSequence
        var progress: Progress
        var observation: OperationSnapshot?
        /// Retain the reader until the owner confirms the handoff or a terminal outcome.
        var uncertainLease: ArtifactLease?

        var isSettled: Bool {
            guard case .observed(let state) = progress else { return false }
            return state.isTerminal && uncertainLease == nil
        }
    }

    private static let maximumAdmissions = 64
    private let owners: DeepLinkInstallOwners?
    private let clock: any MonotonicClock
    private let lifetime: UInt64
    private let date: @Sendable () -> Date
    private var staged: [PendingActionReference: Ticket] = [:]
    private var activeSources: Set<DownloadRequestFingerprint> = []
    private var submissions: [OperationID: Submission] = [:]

    init(owners: DeepLinkInstallOwners? = nil, clock: any MonotonicClock = DeepLinkMonotonicClock(),
         lifetime: UInt64 = 120_000_000_000, date: @escaping @Sendable () -> Date = { Date() }) {
        self.owners = owners
        self.clock = clock
        self.lifetime = lifetime
        self.date = date
    }

    func stage(_ raw: String, in scene: ScenePresentationID) throws -> UntrustedRoute {
        let source = try DeepLinkInstallSource(raw)
        staged = staged.filter { !$0.value.deadline.isExpired(at: clock.now()) }
        guard staged.count < Self.maximumAdmissions else { throw deepLinkFailure(.unavailable) }
        let reference = PendingActionReference(id: UUID())
        let route = UntrustedRoute(host: .install, actionReference: reference, nonce: RouteNonce(id: UUID()))
        staged[reference] = Ticket(route: route, source: source,
                                   deadline: try MonotonicDeadline.after(nanoseconds: lifetime, using: clock), scene: scene)
        return route
    }

    func discard(_ route: UntrustedRoute, in scene: ScenePresentationID) {
        guard let ticket = staged[route.actionReference], ticket.route == route, ticket.scene == scene else { return }
        staged.removeValue(forKey: route.actionReference)
    }

    /// The one-use route carries no URL or authority. Only the exact active scene may
    /// exchange it for the scoped flow. Mutations stay behind the two owner ports.
    func route(_ route: UntrustedRoute, interaction: InteractionPolicy, presentation: Presentation,
               decide: DeepLinkInstallDecision) async throws -> RouteDecision {
        do {
            return try await performRoute(route, interaction: interaction, presentation: presentation, decide: decide)
        } catch {
            throw Failure.normalized(error, as: deepLinkFailure(.unavailable).classification)
        }
    }

    private func performRoute(_ route: UntrustedRoute, interaction: InteractionPolicy, presentation: Presentation,
                              decide: DeepLinkInstallDecision) async throws -> RouteDecision {
        guard interaction == .foreground else { throw deepLinkFailure(.unavailable) }
        guard !presentation.submitted, let ticket = staged[route.actionReference],
              ticket.route == route, ticket.scene == presentation.scene.sceneID else {
            throw deepLinkFailure(.staleGeneration)
        }
        staged.removeValue(forKey: route.actionReference)
        try check(ticket.deadline, presentation)
        guard let owners else { throw deepLinkFailure(.unavailable) }
        let key = ticket.source.fingerprint
        guard activeSources.count < Self.maximumAdmissions, activeSources.insert(key).inserted else {
            throw deepLinkFailure(.unavailable)
        }
        defer { activeSources.remove(key) }

        let current = try await owners.observeAdmission(key, ticket.deadline)
        try check(ticket.deadline, presentation)
        let context = current.context
        guard context.configurationRevision.rawValue > 0 else { throw deepLinkFailure(.staleGeneration) }
        if let prior = submissions.values.first(where: {
            $0.source == key && $0.plan.context.scope == context.scope && !$0.isSettled
        }) {
            guard prior.plan.context.generations == context.generations else { throw deepLinkFailure(.staleGeneration) }
            return .operationNavigation(prior.plan.operationID)
        }
        if let prior = current.existing {
            let snapshot = prior.snapshot
            guard prior.fingerprint == key, snapshot.plan.kind == .install,
                  snapshot.scope == context.scope, snapshot.generations == context.generations,
                  snapshot.revision.rawValue > 0 else { throw deepLinkFailure(.staleGeneration) }
            let observed = Self.progress(of: snapshot)
            if !snapshot.state.isTerminal || observed == .recoveryRequired {
                try track(snapshot.plan, attempt: snapshot.attemptID, for: key, artifact: nil,
                          cursor: snapshot.revision, progress: observed, observation: snapshot, lease: nil)
                return .operationNavigation(snapshot.operationID)
            }
            // The previous operation is settled. A new foreground action still needs
            // both approvals and a new plan from the installation owner.
        }
        guard !ticket.source.usesHTTP || current.allowsHTTP else { throw deepLinkFailure(.unavailable) }
        try makeSubmissionRoom()

        let acquisition = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        _ = try await approve(.download(origin: ticket.source.origin, usesHTTP: ticket.source.usesHTTP), operation: acquisition,
                              current: current, ticket: ticket, presentation: presentation, decide: decide, owners: owners)
        let consent = ticket.source.usesHTTP
            ? try HTTPOriginConsent(id: UUID(), origin: ticket.source.url, scope: context.scope, generations: context.generations,
                                    consentedAt: date()) : nil
        let policy = try AcquisitionPolicy(httpOriginConsent: consent)
        let spec = try AcquisitionSpec(download: DownloadIdentity(downloadID: DownloadID(rawValue: UUID()), requestFingerprint: key),
                                       operation: acquisition, scope: context.scope, generations: context.generations,
                                       source: .remote(ticket.source.url), deadline: ticket.deadline)
        try spec.validate(policy: policy, operation: acquisition, scope: context.scope, generations: context.generations, at: clock.now())
        let lease = try await owners.artifacts.acquire(spec, policy: policy)
        // A foreign lease could still be active in its original operation. Do not send
        // release for it; the M08 owner keeps authority over that borrower.
        guard lease.operation == acquisition, lease.scope == context.scope, lease.generations == context.generations else {
            throw deepLinkFailure(.staleGeneration)
        }
        do {
            try await revalidate(current, ticket: ticket, presentation: presentation, owners: owners)
            try lease.validate(operation: acquisition, scope: context.scope, generations: context.generations, at: clock.now())
            guard lease.deadline.instant <= ticket.deadline.instant, lease.artifact.byteCount <= policy.maximumCompressedBytes else {
                throw deepLinkFailure(.integrityFailure)
            }
            let manifest = try await owners.artifacts.inspect(lease.artifact, policy: ArchivePolicy())
            try await revalidate(current, ticket: ticket, presentation: presentation, owners: owners)
            guard manifest.artifactID == lease.artifact.id, manifest.platform == current.platform,
                  lease.artifact.manifestID.map({ $0 == manifest.id }) ?? true else {
                throw deepLinkFailure(.integrityFailure)
            }
            if let prior = submissions.values.first(where: {
                $0.artifact == lease.artifact.id && $0.plan.context.scope == context.scope && !$0.isSettled
            }) {
                guard prior.plan.context.generations == context.generations else { throw deepLinkFailure(.staleGeneration) }
                await owners.artifacts.release(lease)
                return .operationNavigation(prior.plan.operationID)
            }
            let target = ApplicationSelection.imported(artifactID: lease.artifact.id, manifestID: manifest.id,
                                                       originalBundleID: manifest.originalMainBundleID)
            let selection = try SelectionContext(scope: context.scope, selectedApplications: [target],
                configurationRevision: context.configurationRevision, generations: context.generations,
                interactionPolicy: .foreground, deadline: ticket.deadline)
            let plan = try await owners.applications.prepare(.install, context: selection)
            try await revalidate(current, ticket: ticket, presentation: presentation, owners: owners)
            guard plan.command == .install, plan.selection == selection, plan.inputArtifact == lease.artifact,
                  plan.manifest == manifest, plan.acquisition == nil, plan.operationPlan.parentOperationID == nil,
                  plan.expectedInstalledApplications.isEmpty,
                  Self.matchesProvisioningTargets(plan, manifest: manifest) else { throw deepLinkFailure(.integrityFailure) }
            let disclosure = DeepLinkInstallDisclosure.install(bundle: manifest.originalMainBundleID,
                digestSuffix: String(lease.artifact.id.digest.digest.hex.suffix(12)).uppercased())
            let approval = try await approve(disclosure, operation: plan.identity, current: current, ticket: ticket,
                                             presentation: presentation, decide: decide, owners: owners)
            try lease.validate(operation: acquisition, scope: context.scope, generations: context.generations, at: clock.now())
            let approved = try plan.including(approval, at: clock.now())
            try approved.validate(currentScope: context.scope, currentSelections: [target],
                                  currentConfigurationRevision: context.configurationRevision,
                                  currentGenerations: context.generations, currentInstalledRevisions: [:],
                                  consumedDecisionIDs: [], at: clock.now())
            // Separate URLs can resolve to the same content while both previews are open.
            guard !submissions.values.contains(where: {
                $0.artifact == lease.artifact.id && $0.plan.context.scope == context.scope && !$0.isSettled
            }) else { throw deepLinkFailure(.staleGeneration) }
            try track(approved.operationPlan, attempt: approved.attemptID, for: key, artifact: lease.artifact.id,
                      cursor: EventSequence(rawValue: 0), progress: .recoveryRequired, lease: lease)
            presentation.submitted = true
            let handle = try await owners.applications.submit(approved, idempotencyKey: approved.operationPlan.requestID)
            guard handle.operationID == approved.operationID, handle.cursor.rawValue > 0 else {
                throw deepLinkFailure(.unknownOutcome, plan: approved)
            }
            submissions[approved.operationID]?.cursor = handle.cursor
            submissions[approved.operationID]?.progress = .submitted
            submissions[approved.operationID]?.uncertainLease = nil
            await owners.artifacts.release(lease)
            return .operationNavigation(approved.operationID)
        } catch {
            if presentation.submitted, let retained = submissions.values.first(where: { $0.source == key && $0.uncertainLease == lease }) {
                let code: FailureCode = (error as? Failure)?.code == .partialEffect ? .partialEffect : .unknownOutcome
                throw deepLinkFailure(code, operationID: retained.plan.operationID, attempt: retained.attempt,
                                      scope: retained.plan.context.scope)
            }
            await owners.artifacts.release(lease)
            throw error
        }
    }

    func progress(_ id: OperationID) -> Progress? { submissions[id]?.progress }

    /// Read the original operation, then request its owner's recovery proposal if needed.
    /// A link can never recover, resume, cancel, or dispatch a new attempt.
    func refresh(_ id: OperationID) async throws -> Progress {
        do {
            return try await readProgress(id)
        } catch {
            throw Failure.normalized(error, as: deepLinkFailure(.unavailable).classification, operationID: id)
        }
    }

    private func readProgress(_ id: OperationID) async throws -> Progress {
        guard let owners, let retained = submissions[id] else { throw deepLinkFailure(.unavailable) }
        let deadline = try MonotonicDeadline.after(nanoseconds: lifetime, using: clock)
        let admission = try await owners.observeAdmission(retained.source, deadline)
        try check(deadline)
        guard admission.context.scope == retained.plan.context.scope,
              admission.context.generations == retained.plan.context.generations else { throw deepLinkFailure(.staleGeneration) }
        let snapshot = try await owners.applications.snapshot(id)
        try check(deadline)
        guard snapshot.plan == retained.plan, snapshot.attemptID == retained.attempt,
              snapshot.revision.rawValue >= retained.cursor.rawValue else { throw deepLinkFailure(.staleGeneration) }
        let observed = Self.progress(of: snapshot)
        if snapshot.state == .interrupted || snapshot.state == .recoveryRequired {
            let proposal = try await owners.applications.reconcile(id)
            try check(deadline)
            guard proposal.owner == .appManagement, proposal.operationID == id, proposal.attemptID == retained.attempt,
                  proposal.planVersion == retained.plan.version, proposal.committedRevision == snapshot.revision,
                  proposal.scope == snapshot.scope, proposal.generations == snapshot.generations,
                  !proposal.expiresAt.isExpired(at: clock.now()) else { throw deepLinkFailure(.staleGeneration) }
        }
        let current = try await owners.observeAdmission(retained.source, deadline)
        try check(deadline)
        guard current.context == admission.context, let entry = submissions[id],
              entry.cursor.rawValue <= snapshot.revision.rawValue,
              entry.cursor != snapshot.revision || (entry.observation.map({ $0 == snapshot }) ?? true) else {
            throw deepLinkFailure(.staleGeneration)
        }
        submissions[id]?.cursor = snapshot.revision
        submissions[id]?.progress = observed
        submissions[id]?.observation = snapshot
        if snapshot.state.isTerminal, observed != .recoveryRequired, let lease = entry.uncertainLease {
            submissions[id]?.uncertainLease = nil
            await owners.artifacts.release(lease)
        }
        return observed
    }

    private func track(_ plan: OperationPlan, attempt: AttemptID, for source: DownloadRequestFingerprint,
                       artifact: ArtifactID?, cursor: EventSequence, progress: Progress,
                       observation: OperationSnapshot? = nil, lease: ArtifactLease?) throws {
        guard submissions[plan.operationID] == nil else { throw deepLinkFailure(.staleGeneration) }
        try makeSubmissionRoom()
        submissions[plan.operationID] = Submission(plan: plan, attempt: attempt, source: source, artifact: artifact,
                                                   cursor: cursor, progress: progress, observation: observation, uncertainLease: lease)
    }

    private func makeSubmissionRoom() throws {
        if submissions.count >= Self.maximumAdmissions {
            // The operation owner retains the authoritative record. Only discard local entries
            // whose terminal outcome was read back and whose reader lease has been released.
            submissions = submissions.filter { !$0.value.isSettled }
        }
        guard submissions.count < Self.maximumAdmissions else { throw deepLinkFailure(.unavailable) }
    }

    private static func progress(of snapshot: OperationSnapshot) -> Progress {
        if snapshot.state == .interrupted || snapshot.state == .recoveryRequired || snapshot.recoveryReason != nil
            || snapshot.hasUnresolvedEffects || snapshot.effectCertainty == .unknown || snapshot.effectCertainty == .partial {
            return .recoveryRequired
        }
        return .observed(snapshot.state)
    }

    private static func matchesProvisioningTargets(_ plan: AppPlan, manifest: BundleManifest) -> Bool {
        guard let targets = plan.provisionPlan?.authorization.targets else { return false }
        let expected = manifest.targets.filter { $0.kind == .mainApplication || $0.kind == .appExtension }
        return targets.count == expected.count && targets.allSatisfy { target in
            expected.contains { item in
                item.path == target.path && item.originalBundleID == target.originalBundleID
                    && item.parentPath == target.parentPath
            }
        }
    }

    private func approve(_ disclosure: DeepLinkInstallDisclosure, operation: OperationIdentity, current: DeepLinkInstallAdmission,
                         ticket: Ticket, presentation: Presentation, decide: DeepLinkInstallDecision,
                         owners: DeepLinkInstallOwners) async throws -> AppDecisionApproval {
        try check(ticket.deadline, presentation)
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: current.context.generations,
            deadline: ticket.deadline, choices: [.approve, .reject])
        let answer = try await decide(request, disclosure, presentation.scene, presentation.validity)
        try await revalidate(current, ticket: ticket, presentation: presentation, owners: owners)
        let validation = DecisionValidationContext(operationID: operation.operationID,
            attemptID: operation.attemptID, generations: current.context.generations)
        let choice: DecisionChoice
        do { choice = try request.validate(answer, in: validation, at: clock.now()) }
        catch DecisionValidationError.expired { throw deepLinkFailure(.deadlineExceeded) }
        catch { throw deepLinkFailure(.staleGeneration) }
        guard choice == .approve else { throw deepLinkFailure(.userRejected) }
        return try AppDecisionApproval(request: request, answer: answer)
    }

    private func revalidate(_ expected: DeepLinkInstallAdmission, ticket: Ticket, presentation: Presentation,
                            owners: DeepLinkInstallOwners) async throws {
        try check(ticket.deadline, presentation)
        let current = try await owners.observeAdmission(ticket.source.fingerprint, ticket.deadline)
        try check(ticket.deadline, presentation)
        guard current == expected else { throw deepLinkFailure(.staleGeneration) }
    }

    private func check(_ deadline: MonotonicDeadline, _ presentation: Presentation? = nil) throws {
        guard !Task.isCancelled, presentation?.validity.isCurrent ?? true else { throw deepLinkFailure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw deepLinkFailure(.deadlineExceeded) }
    }
}

private extension AppPlan {
    /// Carry the exact, separately approved presentation answer to the M11 submit boundary.
    /// The plan identity, selection, capabilities and all artifact/profile inputs are preserved.
    func including(_ approval: AppDecisionApproval, at now: MonotonicInstant) throws -> AppPlan {
        try AppPlan(command: command, selection: selection, operationPlan: operationPlan, attemptID: attemptID,
            expectedInstalledApplications: expectedInstalledApplications, capabilitySnapshots: capabilitySnapshots,
            acquisition: acquisition, inputArtifact: inputArtifact, manifest: manifest, verification: verification,
            signingPlan: signingPlan, signingArtifact: signingArtifact, provisionPlan: provisionPlan,
            profileSet: profileSet, profileValidation: profileValidation, approvals: approvals + [approval], issuedAt: now)
    }
}

private struct DeepLinkMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private func deepLinkFailure(_ code: FailureCode, plan: AppPlan) -> Failure {
    deepLinkFailure(code, operationID: plan.operationID, attempt: plan.attemptID, scope: plan.selection.scope)
}

private func deepLinkFailure(_ code: FailureCode, operationID: OperationID? = nil, attempt: AttemptID? = nil,
                             scope: Scope? = nil) -> Failure {
    let uncertain = code == .unknownOutcome || code == .partialEffect
    let certainty: EffectCertainty = code == .partialEffect ? .partial : .unknown
    return Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .application,
        code: code, phase: uncertain ? .submitted : .validating, retry: uncertain ? .afterReconciliation : .userAction,
        effectCertainty: uncertain ? certainty : (code == .cancelled ? .cancelled : .unavailable),
        recoveryAction: uncertain ? .reconcileEffect : .none), operationID: operationID, attemptID: attempt, scope: scope)
}
