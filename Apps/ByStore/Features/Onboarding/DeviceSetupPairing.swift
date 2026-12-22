import Combine
import Foundation
import ByStoreDomain

/// Created only after confirmation for the selected role and advertised candidate.
@MainActor
final class DeviceSetupPairingDecision: DecisionPort {
    private let expected: DecisionRequest
    private let clock: any MonotonicClock
    private let admit: @MainActor () throws -> Void
    private var answered = false

    init(expected: DecisionRequest, clock: any MonotonicClock, admit: @escaping @MainActor () throws -> Void) {
        self.expected = expected
        self.clock = clock
        self.admit = admit
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        guard interaction == .foreground else { throw DeviceSetupIssue.unavailable }
        guard request == expected, !answered else { throw DeviceSetupIssue.stale }
        try admit()
        guard !expected.deadline.isExpired(at: clock.now()) else { throw DeviceSetupIssue.expired }
        answered = true
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
    }
}

/// One operation-scoped PIN adapter. PIN strings exist in a secure input field or in the
/// owner's protected passive session. The published prompt and the returned handle carry no digits.
@MainActor
final class DeviceSetupPairingPrompts: ObservableObject, PairingPINPort {
    struct Prompt: Identifiable {
        let id: UUID
        let passive: Bool
    }

    @Published private(set) var prompt: Prompt?
    @Published private(set) var problem: DeviceSetupIssue?
    private let expected: DeviceRequestContext
    private let role: PairingRole
    private let protocolKind: PairingProtocol
    private let clock: any MonotonicClock
    private let admit: @MainActor () throws -> Void
    private let livePeer: @MainActor (DeviceRequestContext) -> PairingPeerBinding?
    private let seal: @MainActor (String, PairingPINChallenge) throws -> SecretInput
    private let discard: @MainActor (SecretInput, DeviceRequestContext) async throws -> Void

    private var waiting: (PairingPINChallenge, CheckedContinuation<SecretInput, any Error>)?
    private var passiveDisclosure: (PairingPINChallenge, @MainActor () throws -> String)?
    private var timer: Task<Void, Never>?
    private var issued = false
    private var retired = false

    init(expected: DeviceRequestContext, role: PairingRole, protocolKind: PairingProtocol,
         access: DeviceSetupAccess, admit: @escaping @MainActor () throws -> Void) {
        self.expected = expected
        self.role = role
        self.protocolKind = protocolKind
        self.admit = admit
        clock = access.clock
        livePeer = access.livePeer
        seal = access.sealPIN
        discard = access.discardInput
    }

    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput {
        guard !issued, prompt == nil else { throw DeviceSetupIssue.stale }
        try check(challenge)
        let id = UUID()
        let input = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try check(challenge)
                    waiting = (challenge, continuation)
                    problem = nil
                    prompt = Prompt(id: id, passive: false)
                    scheduleExpiry(id: id, deadline: challenge.context.deadline)
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.dismiss(id: id, with: .cancelled) }
        }
        // A scene or verified peer may have changed before the waiting owner could resume.
        do {
            try check(challenge)
            return input
        } catch {
            await discardUnclaimed(input)
            throw error
        }
    }

    func submit(_ pin: String, promptID: UUID) {
        guard prompt?.id == promptID, let (challenge, _) = waiting else { return }
        guard Self.validPIN(pin) else {
            problem = .wrongPIN
            return
        }
        var input: SecretInput?
        do {
            try check(challenge)
            let protected = try seal(pin, challenge)
            input = protected
            guard let peer = livePeer(expected) else { throw DeviceSetupIssue.wrongPeer }
            try challenge.validate(protected, currentPeer: peer, currentScope: expected.scope,
                                   currentGenerations: expected.generations, at: clock.now())
            issued = true
            finish(.success(protected))
        } catch {
            if let input { Task { await discardUnclaimed(input) } }
            finish(.failure(error))
        }
    }

    /// The listener supplies a reader backed by its protected session, scoped to this challenge.
    /// The presentation does not copy the PIN to decision, observation, or configuration state.
    func showPassiveCode(for challenge: PairingPINChallenge, read: @escaping @MainActor () throws -> String) throws {
        guard role == .passive, !issued, prompt == nil else { throw DeviceSetupIssue.stale }
        try check(challenge)
        let id = UUID()
        passiveDisclosure = (challenge, read)
        prompt = Prompt(id: id, passive: true)
        scheduleExpiry(id: id, deadline: challenge.context.deadline)
    }

    func passiveCode(for id: UUID) -> String? {
        guard prompt?.id == id, let (challenge, read) = passiveDisclosure,
              (try? check(challenge)) != nil, let pin = try? read(), Self.validPIN(pin) else { return nil }
        return pin
    }

    func close() {
        retired = true
        finish(.failure(DeviceSetupIssue.cancelled))
    }

    func dismiss(id: UUID, with issue: DeviceSetupIssue = .cancelled) {
        guard id == prompt?.id else { return }
        finish(.failure(issue))
    }

    private func check(_ challenge: PairingPINChallenge) throws {
        guard !retired else { throw DeviceSetupIssue.cancelled }
        try admit()
        // The owner may shorten a challenge deadline. All attempt and identity fields stay exact.
        let context = challenge.context
        guard context.operation == expected.operation, context.scope == expected.scope,
              context.generations == expected.generations, context.deadline.instant <= expected.deadline.instant,
              challenge.peer.protocolKind == protocolKind else { throw DeviceSetupIssue.stale }
        guard let current = livePeer(expected), current == challenge.peer else { throw DeviceSetupIssue.wrongPeer }
        try context.validate(currentScope: expected.scope, currentGenerations: expected.generations,
                             at: clock.now(), expectedDevice: current.deviceID)
    }

    private func scheduleExpiry(id: UUID, deadline: MonotonicDeadline) {
        let now = clock.now().uptimeNanoseconds
        let limit = deadline.instant.uptimeNanoseconds
        timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: limit > now ? limit - now : 0)
                self?.dismiss(id: id, with: .expired)
            } catch { return }
        }
    }

    private func finish(_ result: Result<SecretInput, any Error>) {
        let waiting = waiting
        self.waiting = nil
        passiveDisclosure = nil
        problem = nil
        prompt = nil
        timer?.cancel()
        timer = nil
        waiting?.1.resume(with: result)
    }

    private func discardUnclaimed(_ input: SecretInput) async {
        // The exchange has not transferred the input to M10. M17 owns idempotent slot cleanup.
        guard expected.owns(input, for: .pairingChallenge) else { return }
        _ = try? await Task { try await self.discard(input, self.expected) }.value
    }

    private static func validPIN(_ pin: String) -> Bool {
        pin.utf8.count == 6 && pin.utf8.allSatisfy { (48...57).contains($0) }
    }
}
