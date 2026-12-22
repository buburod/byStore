import Combine
import Dispatch
import Foundation
import ByStoreDomain

/// The only durable value onboarding consumes. The installation snapshot ID fences its CAS.
struct OnboardingCompletion: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let snapshotID: ConfigSnapshotID
    let isComplete: Bool

    var description: String { "OnboardingCompletion(<redacted>)" }
    var debugDescription: String { description }
}

protocol OnboardingCompletionPort: Sendable {
    func readOnboardingCompletion() async throws -> OnboardingCompletion
    func writeOnboardingCompletion(
        _ isComplete: Bool, expected: ConfigSnapshotID, before deadline: MonotonicDeadline
    ) async throws -> OnboardingCompletion
}

enum OnboardingOwnerAction: CaseIterable, Hashable, Sendable {
    case importPairingFile, getVPN, verifyVPN, signIn

    var step: OnboardingStep {
        switch self {
        case .importPairingFile: .pairing
        case .getVPN, .verifyVPN: .externalVPN
        case .signIn: .account
        }
    }

    var label: String {
        switch self {
        case .importPairingFile: "Choose pairing file"
        case .getVPN: "Get the VPN app"
        case .verifyVPN: "Connect and verify VPN"
        case .signIn: "Sign in with Apple Account"
        }
    }
}

/// A current display projection and explicit presentation callback from composed setup owners.
/// Credential intake, external URL admission and device readiness checks stay with those owners.
struct OnboardingOwnerPresentation {
    struct Evidence: Equatable, Sendable {
        let snapshotID: ConfigSnapshotID
        let observed: Set<OnboardingStep>
        let availableActions: Set<OnboardingOwnerAction>
    }

    let current: @MainActor @Sendable (ConfigSnapshotID) -> Evidence?
    let present: @MainActor @Sendable (OnboardingOwnerAction, ConfigSnapshotID) -> Void
}

enum OnboardingMode: Equatable, Sendable { case initial, replay }

struct OnboardingPage: Equatable, Sendable {
    let id = UUID()
    let mode: OnboardingMode
    let step: OnboardingStep
}

/// A visible diagnostics confirmation belongs to one active scene and one saved revision.
struct OnboardingResetConfirmation: Sendable {
    fileprivate let completed: OnboardingCompletion
    fileprivate let scene: UUID
}

/// Owns one scene's navigation and observes the existing M01/M02 metadata port. Operations
/// may time out for the view while the producer drains. A fresh read reconciles a lost reply.
@MainActor
final class OnboardingPagesAndReplay: ObservableObject {
    @Published private(set) var page: OnboardingPage?
    @Published private(set) var saved: OnboardingCompletion?
    @Published private(set) var evidence: OnboardingOwnerPresentation.Evidence?
    @Published private(set) var problem: FailureCode?
    @Published private(set) var isBusy = false
    @Published private(set) var canInteract = false

    private enum Request: Sendable {
        case read
        case change(Bool, ConfigSnapshotID)
    }

    private enum Reply {
        case observed(OnboardingCompletion)
        case failed(FailureCode)
    }

    private struct Work {
        let id: UUID
        let worker: Task<Void, Never>
        let timer: Task<Void, Never>
        var retired = false
    }

    private let completion: any OnboardingCompletionPort
    private let owners: OnboardingOwnerPresentation?
    private let clock: any MonotonicClock
    private let lifetime: UInt64
    private let waitForDeadline: @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void
    private var work: Work?
    private var startupObserved = false
    private var sceneActive = false
    private var sceneEpoch = UUID()
    private var readWhenIdle = false
    private var offerInitialSetup = true
    private var initialStep: OnboardingStep = .welcome
    private var needsRead = true

    init(
        completion: any OnboardingCompletionPort,
        owners: OnboardingOwnerPresentation? = nil,
        clock: any MonotonicClock = OnboardingMonotonicClock(),
        lifetime: UInt64 = 30_000_000_000,
        waitForDeadline: @escaping @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void = OnboardingPagesAndReplay.sleep
    ) {
        self.completion = completion
        self.owners = owners
        self.clock = clock
        self.lifetime = lifetime
        self.waitForDeadline = waitForDeadline
    }

    var canChangeCompletion: Bool { canInteract && work == nil && !needsRead && saved != nil }

    @discardableResult
    func startupDidFinish(schemaReady: Bool) -> Task<Void, Never>? {
        startupObserved = schemaReady
        if !schemaReady {
            sceneEpoch = UUID()
            canInteract = false
            page = nil
            evidence = nil
            needsRead = true
            retireWork()
            return nil
        }
        canInteract = sceneActive
        return refresh()
    }

    @discardableResult
    func setSceneActive(_ active: Bool) -> Task<Void, Never>? {
        guard active != sceneActive else { return nil }
        sceneActive = active
        sceneEpoch = UUID()
        canInteract = active && startupObserved
        if active { return refresh() }
        evidence = nil
        needsRead = true
        retireWork()
        return nil
    }

    func stopScene() {
        startupObserved = false
        sceneActive = false
        sceneEpoch = UUID()
        canInteract = false
        page = nil
        evidence = nil
        saved = nil
        problem = nil
        offerInitialSetup = true
        initialStep = .welcome
        needsRead = true
        retireWork()
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard canInteract else { return nil }
        if let work {
            // Foreground reentry during a retired task waits for the owner to drain.
            if work.retired { readWhenIdle = true }
            return work.worker
        }
        return start(.read)
    }

    func openReplay() {
        guard canInteract, let saved, !isBusy else { return }
        offerInitialSetup = false
        page = OnboardingPage(mode: .replay, step: .welcome)
        readOwnerEvidence(for: saved.snapshotID)
    }

    func resumeInitialSetup() {
        guard canInteract, saved?.isComplete == false, page == nil else { return }
        offerInitialSetup = true
        page = OnboardingPage(mode: .initial, step: initialStep)
    }

    func close() {
        guard canInteract, !isBusy else { return }
        offerInitialSetup = false
        page = nil
    }

    func back() {
        move(by: -1)
    }

    func continuePage() {
        guard let page, page.mode == .replay || page.step == .welcome || isObserved(page.step) else { return }
        move(by: 1)
    }

    func setUpLater() {
        guard let page, page.mode == .initial, Self.prerequisites.contains(page.step) else { return }
        move(by: 1)
    }

    func isObserved(_ step: OnboardingStep) -> Bool { evidence?.observed.contains(step) == true }

    func canPresent(_ action: OnboardingOwnerAction) -> Bool {
        canChangeCompletion && page?.mode == .initial && page?.step == action.step
            && evidence?.availableActions.contains(action) == true
    }

    func present(_ action: OnboardingOwnerAction) {
        guard canInteract, let saved, page?.mode == .initial, page?.step == action.step else { return }
        // Recheck the injected owner's current scoped projection before even presenting its UI.
        readOwnerEvidence(for: saved.snapshotID)
        guard canPresent(action) else { return }
        owners?.present(action, saved.snapshotID)
    }

    @discardableResult
    func finish() -> Task<Void, Never>? {
        guard canInteract, !isBusy, let page, page.step == .completion else { return nil }
        if page.mode == .replay {
            close()
            return nil
        }
        guard canChangeCompletion, let saved, !saved.isComplete else { return nil }
        return start(.change(true, saved.snapshotID))
    }

    func proposeReset() -> OnboardingResetConfirmation? {
        guard canChangeCompletion, page == nil, let saved, saved.isComplete else { return nil }
        return OnboardingResetConfirmation(completed: saved, scene: sceneEpoch)
    }

    /// The caller presents explicit confirmation. Replay has no path to this operation.
    @discardableResult
    func resetCompletion(_ confirmation: OnboardingResetConfirmation) -> Task<Void, Never>? {
        guard canChangeCompletion, page == nil, let saved,
              confirmation.scene == sceneEpoch, confirmation.completed == saved else { return nil }
        // Like the reference diagnostics action, this affects the next presentation, not startup.
        offerInitialSetup = false
        initialStep = .welcome
        return start(.change(false, saved.snapshotID))
    }

    static let prerequisites: [OnboardingStep] = [.pairing, .externalVPN, .account]

    private func move(by offset: Int) {
        guard canInteract, !isBusy, let page,
              let index = OnboardingStep.allCases.firstIndex(of: page.step) else { return }
        let next = index + offset
        guard OnboardingStep.allCases.indices.contains(next) else { return }
        let nextStep = OnboardingStep.allCases[next]
        if page.mode == .initial { initialStep = nextStep }
        self.page = OnboardingPage(mode: page.mode, step: nextStep)
        if let saved { readOwnerEvidence(for: saved.snapshotID) }
    }

    private func readOwnerEvidence(for snapshotID: ConfigSnapshotID) {
        guard canInteract, let current = owners?.current(snapshotID), current.snapshotID == snapshotID else {
            evidence = nil
            return
        }
        evidence = current
    }

    private func start(_ request: Request) -> Task<Void, Never>? {
        guard let deadline = try? MonotonicDeadline.after(nanoseconds: lifetime, using: clock) else {
            problem = .invalidInput
            return nil
        }
        let id = UUID()
        let port = completion
        let clock = self.clock
        let wait = waitForDeadline
        isBusy = true
        problem = nil
        let worker = Task { [weak self] in
            guard !deadline.isExpired(at: clock.now()) else {
                self?.receive(.failed(.deadlineExceeded), for: request, id: id, before: deadline)
                return
            }
            let result: Reply
            do {
                try Task.checkCancellation()
                let value: OnboardingCompletion
                switch request {
                case .read:
                    value = try await port.readOnboardingCompletion()
                case .change(let valueToSave, let expected):
                    value = try await port.writeOnboardingCompletion(valueToSave, expected: expected, before: deadline)
                }
                result = .observed(value)
            } catch let failure as Failure {
                result = .failed(failure.code)
            } catch is CancellationError {
                result = .failed(.cancelled)
            } catch {
                result = .failed(.unavailable)
            }
            self?.receive(result, for: request, id: id, before: deadline)
        }
        let timer = Task { [weak self] in
            do {
                try await wait(deadline, clock)
                guard !Task.isCancelled else { return }
                self?.expire(id, code: deadline.isExpired(at: clock.now()) ? .deadlineExceeded : .unavailable)
            } catch {
                guard !Task.isCancelled else { return }
                self?.expire(id, code: .unavailable)
            }
        }
        work = Work(id: id, worker: worker, timer: timer)
        return worker
    }

    private func receive(
        _ result: Reply, for request: Request, id: UUID, before deadline: MonotonicDeadline
    ) {
        guard let work, work.id == id else { return }
        self.work = nil
        work.timer.cancel()
        isBusy = false
        if work.retired || !canInteract {
            if readWhenIdle { readWhenIdle = false; refresh() }
            return
        }
        guard !deadline.isExpired(at: clock.now()) else {
            problem = .deadlineExceeded
            needsRead = true
            return
        }
        switch result {
        case .failed(let code):
            problem = code
            needsRead = true
        case .observed(let value):
            guard accepts(value, for: request) else {
                problem = .staleGeneration
                needsRead = true
                return
            }
            saved = value
            needsRead = false
            readOwnerEvidence(for: value.snapshotID)
            if value.isComplete, page?.mode == .initial {
                close()
            } else if !value.isComplete, page == nil, offerInitialSetup {
                resumeInitialSetup()
            }
        }
    }

    private func accepts(_ value: OnboardingCompletion, for request: Request) -> Bool {
        guard (try? Scope(installationID: value.snapshotID.scope.installationID)) == value.snapshotID.scope,
              value.snapshotID.schemaVersion == SettingSchema.v1Version,
              value.snapshotID.revision.rawValue > 0 else { return false }
        if let saved {
            guard value.snapshotID.scope == saved.snapshotID.scope,
                  value.snapshotID.schemaVersion == saved.snapshotID.schemaVersion,
                  value.snapshotID.revision.rawValue >= saved.snapshotID.revision.rawValue,
                  value.snapshotID.revision != saved.snapshotID.revision || value.isComplete == saved.isComplete else {
                return false
            }
        }
        if case .change(let expectedValue, let expectedID) = request {
            return value.isComplete == expectedValue && (try? expectedID.revision.successor()) == value.snapshotID.revision
        }
        return true
    }

    private func expire(_ id: UUID, code: FailureCode) {
        guard work?.id == id else { return }
        needsRead = true
        problem = code
        retireWork()
    }

    private func retireWork() {
        readWhenIdle = false
        isBusy = false
        work?.retired = true
        work?.worker.cancel()
        work?.timer.cancel()
    }

    private nonisolated static func sleep(_ deadline: MonotonicDeadline, _ clock: any MonotonicClock) async throws {
        let now = clock.now().uptimeNanoseconds
        if now < deadline.instant.uptimeNanoseconds {
            try await Task.sleep(nanoseconds: deadline.instant.uptimeNanoseconds - now)
        }
    }
}

private struct OnboardingMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}
