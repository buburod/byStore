import ByStoreDomain
import ByStoreWorkflows
import Foundation

/// The app composition resolves one current, authorized invocation. No donated
/// shortcut or system intent contains a runnable M11 command.
actor SiriRefreshIngress {
    static let application = SiriRefreshIngress()

    struct Invocation: Sendable {
        let workflow: SiriShortcutsRefresh
        let trigger: BackgroundTrigger
    }

    typealias Select = @Sendable () throws -> Invocation?
    private var select: Select?

    func register(_ select: @escaping Select) throws {
        guard self.select == nil else { throw Self.failure(.conflictingIdentity) }
        self.select = select
    }

    func perform(continueInForeground: @escaping SiriShortcutsRefresh.ContinueInForeground) async throws -> TriggerCompletion {
        if Task.isCancelled { throw Self.failure(.cancelled) }
        guard let invocation = try select?() else { throw Self.failure(.unavailable) }
        return try await invocation.workflow.perform(invocation.trigger, continueInForeground: continueInForeground)
    }

    static func failure(_ code: FailureCode) -> Failure {
        .init(classification: .init(domain: code == .cancelled ? .cancellation : .application,
            code: code, phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}

/// Callback entry point for the app's supported legacy intent registration.
/// Confirmation belongs to the ingress owner. Handle shares the modern workflow.
struct LegacyRefreshIntentHandler: Sendable {
    let ingress: SiriRefreshIngress

    @discardableResult
    func handle(continueInForeground: @escaping SiriShortcutsRefresh.ContinueInForeground,
                completion: @escaping @Sendable (Result<TriggerCompletion, Failure>) -> Void) -> Task<Void, Never> {
        Task {
            let result: Result<TriggerCompletion, Failure>
            do {
                result = .success(try await ingress.perform(continueInForeground: continueInForeground))
            } catch let failure as Failure {
                result = .failure(failure)
            } catch is CancellationError {
                result = .failure(SiriRefreshIngress.failure(.cancelled))
            } catch {
                result = .failure(SiriRefreshIngress.failure(.backendFailure))
            }
            completion(result)
        }
    }
}
