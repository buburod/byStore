import Combine
import Foundation
import ByStoreDomain

struct DeviceSetupFileReview: Hashable, CustomStringConvertible {
    let request: DeviceSetupRequest
    let input: PairingInput
    var description: String { "DeviceSetupFileReview(<redacted>)" }
}

struct DeviceSetupWirelessReview: Hashable, CustomStringConvertible {
    let request: DeviceSetupRequest
    let candidate: DeviceCandidate
    let role: PairingRole
    var description: String { "DeviceSetupWirelessReview(<redacted>)" }
}

enum DeviceSetupNotice: String {
    case fileSaved = "Pairing file saved. Refresh to verify the live device."
    case wirelessSaved = "Pairing saved. Refresh to verify the required service."
    case routeSaved = "Route preference saved. Refresh after the device owner activates the route."
    case vpnOpened = "Return from VPN setup and run the device checks."
}

/// Presentation retains expiring observations, never a service lease. The composed M10/M02
/// owner supplies the current context and independently settles each write or route change.
@MainActor
final class DeviceSetupModel: ObservableObject {
    @Published private(set) var target: DeviceSetupTarget?
    @Published private(set) var observation: DeviceSetupDiagnostics?
    @Published private(set) var discoveries: [DeviceCandidate] = []
    @Published private(set) var fileTicket: DeviceSetupRequest?
    @Published private(set) var fileReview: DeviceSetupFileReview?
    @Published private(set) var wirelessReview: DeviceSetupWirelessReview?
    @Published private(set) var pairingPrompts: DeviceSetupPairingPrompts?
    @Published private(set) var pending: DeviceSetupPending?
    @Published private(set) var issue: DeviceSetupIssue?
    @Published private(set) var notice: DeviceSetupNotice?
    @Published private(set) var busy = false

    private let access: DeviceSetupAccess
    private let scene: @MainActor () -> IdentityDecisionScene?
    private var running: UUID?
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var fileReviewTimer: Task<Void, Never>?

    init(access: DeviceSetupAccess, scene: @escaping @MainActor () -> IdentityDecisionScene?) {
        self.access = access
        self.scene = scene
    }

    var now: MonotonicInstant { access.clock.now() }
    var currentObservation: DeviceSetupDiagnostics? {
        guard pending == nil, let live = access.current(), live.interrupted == nil,
              let observation, observation.request.target == live.target,
              observation.request.scene == scene(),
              observation.readiness.observedAt <= now, now < observation.readiness.expiresAt else { return nil }
        return observation
    }

    func canUse(_ capability: DeviceCapability) -> Bool {
        !busy && qualifies(capability)
    }

    private func qualifies(_ capability: DeviceCapability) -> Bool {
        if case .qualified = currentObservation?.capability(capability, at: now) { return true }
        return false
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard !busy, pending == nil, let origin = scene() else { return nil }
        clearReviews()
        invalidateObservations()
        guard let live = access.current() else {
            target = nil
            notice = nil
            issue = .unavailable
            return nil
        }
        issue = nil
        notice = nil
        target = live.target
        if let interrupted = live.interrupted {
            guard interrupted.request.target.scope == live.target.scope else {
                issue = .stale
                target = nil
                return nil
            }
            pending = interrupted
            issue = .unknown
            return nil
        }
        guard let request = makeRequest(live.target, scene: origin) else { return nil }
        return start(request) { run in
            let result = try await self.access.diagnostics(request)
            try self.admit(request, run: run)
            guard let current = self.access.current()?.target else { throw DeviceSetupIssue.stale }
            try result.validate(for: request, current: current, at: self.now)
            self.observation = result
        }
    }

    @discardableResult
    func discover() -> Task<Void, Never>? {
        guard canUse(.discovery), let target, target.path.kind == .localNetwork,
              let origin = scene(), let request = makeRequest(target, scene: origin) else { return nil }
        clearReviews()
        discoveries = []
        return start(request) { run in
            guard self.qualifies(.discovery) else { throw DeviceSetupIssue.notQualified }
            let query = try DiscoveryRequest(context: request.context, protocols: [target.path.protocolKind],
                                             routeKinds: [target.path.kind])
            let stream = try await self.access.discover(query)
            try self.admit(request, run: run)
            var found: [DeviceCandidate] = []
            for try await candidate in stream {
                try self.admit(request, run: run)
                guard found.count < query.maximumCandidates, !found.contains(where: { $0.id == candidate.id }),
                      query.routeKinds.contains(candidate.route), !candidate.protocols.isDisjoint(with: query.protocols)
                else { throw DeviceSetupIssue.stale }
                found.append(candidate)
            }
            try self.admit(request, run: run)
            self.discoveries = found
        }
    }

    func chooseFile() -> DeviceSetupRequest? {
        guard canUse(.recordImport), let target, let origin = scene(),
              let request = makeRequest(target, scene: origin) else { return nil }
        clearReviews()
        fileTicket = request
        return request
    }

    func cancelFileSelection(_ expected: DeviceSetupRequest) {
        if fileTicket == expected { fileTicket = nil }
    }

    @discardableResult
    func inspectFile(_ url: URL, for expected: DeviceSetupRequest) -> Task<Void, Never>? {
        guard fileTicket == expected, !busy else { return nil }
        fileTicket = nil
        guard url.isFileURL, canUse(.recordImport) else {
            issue = url.isFileURL ? .stale : .invalidPairingFile
            return nil
        }
        return start(expected, invalid: .invalidPairingFile) { run in
            guard self.qualifies(.recordImport) else { throw DeviceSetupIssue.notQualified }
            let candidate = try await self.access.stageFile(url, expected)
            do {
                try self.admit(expected, run: run)
                try self.validate(candidate, request: expected)
                self.offerFileReview(DeviceSetupFileReview(request: expected, input: candidate))
            } catch {
                await self.release(candidate.input, for: expected, reportFailure: false)
                throw error
            }
        }
    }

    @discardableResult
    func confirmImport(_ review: DeviceSetupFileReview) -> Task<Void, Never>? {
        guard fileReview == review, canUse(.recordImport) else { return nil }
        let request = review.request
        return start(request, invalid: .invalidPairingFile) { _ in
            guard self.qualifies(.recordImport) else { throw DeviceSetupIssue.notQualified }
            try self.validate(review.input, request: request)
            let pending = DeviceSetupPending(
                request: request, change: .file(review.input.claimedDigest, formatVersion: review.input.formatVersion)
            )
            self.fileReviewTimer?.cancel()
            self.fileReviewTimer = nil
            self.fileReview = nil
            try await self.handoff(pending) {
                try await self.access.importRecord(review.input, pending)
            }
        }
    }

    func reviewWireless(_ candidate: DeviceCandidate, role: PairingRole) {
        let capability: DeviceCapability = role == .active ? .pairActive : .pairPassive
        guard canUse(capability), let target, target.path.protocolKind == .remotePairing,
              let origin = scene(), let observation = currentObservation,
              candidate.route == target.path.kind, candidate.protocols.contains(target.path.protocolKind),
              (role == .active ? discoveries : observation.listeners).contains(candidate),
              let request = makeRequest(target, scene: origin) else { return }
        clearReviews()
        wirelessReview = DeviceSetupWirelessReview(request: request, candidate: candidate, role: role)
    }

    @discardableResult
    func confirmWireless(_ review: DeviceSetupWirelessReview) -> Task<Void, Never>? {
        let capability: DeviceCapability = review.role == .active ? .pairActive : .pairPassive
        guard wirelessReview == review, canUse(capability) else { return nil }
        wirelessReview = nil
        let request = review.request
        return start(request) { run in
            guard self.qualifies(capability) else { throw DeviceSetupIssue.notQualified }
            let context = request.context
            let decision = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: context.operation.operationID,
                                               attemptID: context.operation.attemptID, generations: context.generations,
                                               deadline: context.deadline, choices: [.approve, .reject])
            let pairing = try PairingRequest(candidate: review.candidate, expectedDevice: request.target.device,
                                             protocolKind: request.target.path.protocolKind, role: review.role,
                                             context: context, decision: decision, interaction: .foreground)
            let admit: @MainActor @Sendable () throws -> Void = { [weak model = self] in
                guard let model else { throw DeviceSetupIssue.unavailable }
                try model.admit(request, run: run)
            }
            let decisions = DeviceSetupPairingDecision(expected: decision, clock: self.access.clock, admit: admit)
            let prompts = DeviceSetupPairingPrompts(expected: context, role: review.role,
                                                   protocolKind: pairing.protocolKind, access: self.access, admit: admit)
            self.pairingPrompts = prompts
            defer {
                prompts.close()
                if self.pairingPrompts === prompts { self.pairingPrompts = nil }
            }
            let pending = DeviceSetupPending(request: request, change: .wireless(review.role, review.candidate))
            try await self.handoff(pending) {
                try await self.access.pair(pairing, decisions, prompts, pending)
            }
        }
    }

    @discardableResult
    func applyRoute(_ path: DeviceSetupPath, expected frozen: DeviceSetupTarget) -> Task<Void, Never>? {
        guard !busy, pending == nil, path != frozen.path, let origin = scene() else { return nil }
        guard target == frozen, let live = access.current(), live.target == frozen, live.interrupted == nil else {
            issue = .stale
            invalidateObservations()
            return nil
        }
        guard let request = makeRequest(frozen, scene: origin) else { return nil }
        guard path.kind != .usb, frozen.acceptsIPv6 || path.addressOverride?.isIPv6 != true else {
            issue = .invalidRoute
            return nil
        }
        clearReviews()
        return start(request, invalid: .invalidRoute) { _ in
            let pending = DeviceSetupPending(request: request, change: .route(path))
            try await self.handoff(pending) { try await self.access.applyRoute(path, pending) }
        }
    }

    func openVPNSetup() {
        guard !busy, pending == nil, currentObservation?.vpn == .canOpenSetup,
              currentObservation?.request.target.path.kind == .localNetwork else { return }
        invalidateObservations()
        clearReviews()
        if access.openVPNSetup() {
            notice = .vpnOpened
            issue = nil
        } else {
            issue = .unavailable
        }
    }

    @discardableResult
    func reconcile() -> Task<Void, Never>? {
        guard !busy, let pending, let origin = scene(), let target = access.current()?.target,
              target.scope == pending.request.target.scope, let request = makeRequest(target, scene: origin) else { return nil }
        return start(request) { run in
            let reply = try await self.access.reconcile(pending, request)
            guard self.running == run else { return }
            try self.validateObserver(request)
            try self.settle(reply, original: pending)
        }
    }

    func report(_ issue: DeviceSetupIssue) { self.issue = issue }

    func clearReviews() {
        fileTicket = nil
        wirelessReview = nil
        let released = fileReview
        fileReview = nil
        fileReviewTimer?.cancel()
        fileReviewTimer = nil
        if let released { Task { await release(released.input.input, for: released.request, reportFailure: true) } }
    }

    func stop() {
        clearReviews()
        invalidateObservations()
        pairingPrompts?.close()
        pairingPrompts = nil
        worker?.cancel()
        retireWork()
        if pending != nil { issue = .unknown }
    }

    private func start(
        _ request: DeviceSetupRequest, invalid: DeviceSetupIssue = .unavailable,
        _ invoke: @escaping @MainActor (UUID) async throws -> Void
    ) -> Task<Void, Never>? {
        guard !busy else { return nil }
        let run = UUID()
        running = run
        busy = true
        issue = nil
        notice = nil
        let worker = Task {
            defer { if running == run { retireWork() } }
            do {
                try admit(request, run: run)
                try await invoke(run)
            } catch {
                guard running == run else { return }
                let problem = DeviceSetupIssue(error, invalid: invalid)
                issue = pending == nil || problem.needsReconciliation ? problem : .unknown
                if let fileReview, fileReview.request == request, issue != .invalidPairingFile { clearReviews() }
            }
        }
        self.worker = worker
        let start = now.uptimeNanoseconds
        let end = request.context.deadline.instant.uptimeNanoseconds
        timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: end > start ? end - start : 0)
                guard let self, self.running == run else { return }
                self.worker?.cancel()
                self.clearReviews()
                self.pairingPrompts?.close()
                self.retireWork()
                self.issue = self.pending == nil ? .expired : .unknown
            } catch { return }
        }
        return worker
    }

    private func handoff(_ original: DeviceSetupPending, invoke: () async throws -> DeviceSetupReceipt) async throws {
        let run = running
        pending = original
        invalidateObservations()
        let reply = try await invoke()
        guard running == run else { return }
        try validateObserver(original.request)
        try settle(reply, original: original)
    }

    private func settle(_ reply: DeviceSetupReceipt, original: DeviceSetupPending) throws {
        guard pending == original, reply.pending == original,
              let current = access.current()?.target,
              current.scope == original.request.target.scope else { throw DeviceSetupIssue.stale }
        switch reply.outcome {
        case .unresolved(let reason):
            issue = reason == .partial ? .partial : .unknown
            return
        case .rejected(let problem):
            issue = problem
            if problem.needsReconciliation { return }
        case .pairingSaved(let record):
            guard record.peer.protocolKind == original.request.target.path.protocolKind,
                  original.request.target.peer.map({ record.peer == $0 }) ?? true else {
                throw DeviceSetupIssue.wrongPeer
            }
            try record.validate(expectedDevice: original.request.target.device,
                                currentScope: current.scope, currentGenerations: current.generations)
            switch original.change {
            case .file(let digest, let version):
                guard record.identity.contentDigest == digest, record.formatVersion == version,
                      record.status == .unverified || (record.status == .authenticated && current.peer == record.peer)
                else { throw DeviceSetupIssue.stale }
                if let peer = current.peer, peer != record.peer { throw DeviceSetupIssue.wrongPeer }
                notice = .fileSaved
            case .wireless:
                guard record.status == .authenticated, current.peer == record.peer else { throw DeviceSetupIssue.wrongPeer }
                notice = .wirelessSaved
            case .route: throw DeviceSetupIssue.stale
            }
        case .routeSaved(let id, let path):
            guard case .route(let requested) = original.change, path == requested,
                  id == current.configuration, id.scope == original.request.target.configuration.scope,
                  id.revision == (try original.request.target.configuration.revision.successor()),
                  current.path == path || current.path == original.request.target.path else {
                throw DeviceSetupIssue.stale
            }
            notice = .routeSaved
        }
        pending = nil
        target = current
    }

    private func validate(_ input: PairingInput, request: DeviceSetupRequest) throws {
        guard input.context == request.context, input.expectedPeer == request.target.device,
              input.protocolKind == request.target.path.protocolKind else { throw DeviceSetupIssue.wrongPeer }
        try input.validate(expectedDevice: request.target.device, currentScope: request.target.scope,
                           currentGenerations: request.target.generations, at: now)
    }

    private func admit(_ request: DeviceSetupRequest, run: UUID) throws {
        guard running == run else { throw DeviceSetupIssue.cancelled }
        try validateObserver(request)
        guard let current = access.current(), current.target == request.target else { throw DeviceSetupIssue.stale }
        if let interrupted = current.interrupted, interrupted != pending { throw DeviceSetupIssue.unknown }
        try request.context.validate(currentScope: current.target.scope, currentGenerations: current.target.generations,
                                     at: now, expectedDevice: request.target.device)
    }

    private func validateObserver(_ request: DeviceSetupRequest) throws {
        try Task.checkCancellation()
        guard scene() == request.scene else { throw DeviceSetupIssue.stale }
        guard !request.context.deadline.isExpired(at: now) else { throw DeviceSetupIssue.expired }
    }

    private func makeRequest(_ target: DeviceSetupTarget, scene: IdentityDecisionScene) -> DeviceSetupRequest? {
        do {
            return try DeviceSetupRequest(target: target, scene: scene, deadline: access.deadline(),
                                          operation: OperationIdentity(operationID: .init(rawValue: UUID()),
                                                                       attemptID: .init(rawValue: UUID())))
        } catch {
            issue = DeviceSetupIssue(error)
            return nil
        }
    }

    private func invalidateObservations() {
        observation = nil
        discoveries = []
    }

    private func retireWork() {
        running = nil
        busy = false
        worker = nil
        timer?.cancel()
        timer = nil
    }

    private func offerFileReview(_ review: DeviceSetupFileReview) {
        fileReview = review
        let start = now.uptimeNanoseconds
        let end = review.request.context.deadline.instant.uptimeNanoseconds
        fileReviewTimer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: end > start ? end - start : 0)
                guard let self, self.fileReview == review else { return }
                self.issue = .expired
                self.clearReviews()
            } catch { return }
        }
    }

    private func release(_ input: SecretInput, for request: DeviceSetupRequest, reportFailure: Bool) async {
        guard request.context.owns(input, for: .pairingCredential) else { return }
        do { try await Task { try await self.access.discardInput(input, request.context) }.value }
        catch {
            if reportFailure, issue == nil, pending == nil, !busy, fileReview == nil,
               scene() == request.scene, access.current()?.target == request.target { issue = .cleanup }
        }
    }
}
