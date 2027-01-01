#if os(iOS)
import ByStoreDomain
import UIKit

/// Main-actor OS mechanics. The app supplies the authoritative M01/M14 handler;
/// source/catalog results can be combined by M01 through their existing owners.
/// This adapter has no catalog, account, profile or persistence writer.
@MainActor
public final class BackgroundTriggerAdapter {
    public typealias Handler = @Sendable (BackgroundTrigger) async -> UIBackgroundFetchResult
    typealias Begin = @MainActor (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias End = @MainActor (UIBackgroundTaskIdentifier) -> Void

    @MainActor
    public final class Assertion {
        public private(set) var deadline: MonotonicDeadline
        private let endNative: End
        private let onExpiration: @Sendable () -> Void
        private var identifier: UIBackgroundTaskIdentifier?
        private var ended = false
        private(set) var expired = false

        init(deadline: MonotonicDeadline, end: @escaping End, expiration: @escaping @Sendable () -> Void) {
            self.deadline = deadline
            endNative = end
            onExpiration = expiration
        }
        func install(_ identifier: UIBackgroundTaskIdentifier) {
            self.identifier = identifier
            if ended, identifier != .invalid { endNative(identifier); self.identifier = nil }
        }
        func limit(to deadline: MonotonicDeadline) { self.deadline = deadline }
        func expire() {
            guard !expired, !ended else { return }
            expired = true
            end()
            onExpiration()
        }
        public func end() {
            guard !ended else { return }
            ended = true
            if let identifier, identifier != .invalid { self.identifier = nil; endNative(identifier) }
        }
    }

    private let clock: any MonotonicClock
    private let beginNative: Begin
    private let endNative: End
    private let remaining: @MainActor () -> Double
    private var began = false
    private var received = false
    private var receivedToken: BackgroundCompletionToken?
    private var finished = false
    private var revoked = false
    private var runner: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var callback: (@MainActor (UIBackgroundFetchResult) -> Void)?
    private var expiration: (@Sendable () -> Void)?

    public convenience init(clock: any MonotonicClock) {
        self.init(clock: clock, begin: { name, expire in
            UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expire() } }
        }, end: { UIApplication.shared.endBackgroundTask($0) }, remaining: { UIApplication.shared.backgroundTimeRemaining })
    }

    init(clock: any MonotonicClock, begin: @escaping Begin, end: @escaping End, remaining: @escaping @MainActor () -> Double) {
        self.clock = clock
        beginNative = begin
        endNative = end
        self.remaining = remaining
    }

    /// M01 maps this opaque assertion to the existing M14 SystemAssertion.
    /// Its finite deadline cannot extend the trigger, even in the foreground.
    public func acquire(_ request: BudgetRequest, expiration: @escaping @Sendable () -> Void) throws -> Assertion {
        try Task.checkCancellation()
        guard !began, clock.now() < request.trigger.deadline.instant else { throw failure(.unavailable, request.trigger) }
        began = true
        let token = Assertion(deadline: request.trigger.deadline, end: endNative, expiration: expiration)
        let identifier = beginNative("byStore refresh", { token.expire() })
        token.install(identifier)
        guard identifier != .invalid, !token.expired else { token.end(); throw failure(.unavailable, request.trigger) }
        let seconds = remaining(), now = clock.now()
        guard seconds.isFinite, seconds > 0, now < request.trigger.deadline.instant else {
            token.end(); throw failure(.deadlineExceeded, request.trigger)
        }
        let maximum = request.trigger.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let nanos = seconds >= Double(maximum) / 1_000_000_000 ? maximum : UInt64(seconds * 1_000_000_000)
        guard nanos >= request.minimumDurationNanoseconds else { token.end(); throw failure(.deadlineExceeded, request.trigger) }
        if Task.isCancelled { token.end(); throw CancellationError() }
        token.limit(to: .init(instant: try now.advanced(byNanoseconds: nanos)))
        return token
    }

    /// One adapter per wake. Both fetch and remote-notification callbacks use
    /// this entry point; untrusted notification contents supply no authority.
    @discardableResult
    public func receive(_ trigger: BackgroundTrigger, handler: @escaping Handler,
                        expiration: @escaping @Sendable () -> Void,
                        completion: @escaping @MainActor (UIBackgroundFetchResult) -> Void) -> Task<Void, Never>? {
        guard !received else {
            if receivedToken != trigger.completionToken { completion(.failed) }
            return nil
        }
        received = true
        receivedToken = trigger.completionToken
        callback = completion
        self.expiration = expiration
        let now = clock.now()
        guard !revoked, (trigger.source == .fetch || trigger.source == .notification), !trigger.deadline.isExpired(at: now) else {
            finish(.failed); return nil
        }
        let delay = trigger.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        timer = Task {
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            self.expire()
        }
        let task = Task {
            let result = await handler(trigger)
            self.finish(Task.isCancelled || trigger.deadline.isExpired(at: self.clock.now()) ? .failed : result)
            self.runner = nil
        }
        runner = task
        return task
    }

    public func expire() {
        guard !finished else { return }
        revoked = true
        runner?.cancel()
        expiration?()
        if received { finish(.failed) }
    }

    private func finish(_ result: UIBackgroundFetchResult) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        let callback = callback
        self.callback = nil
        expiration = nil
        callback?(result)
    }

    private func failure(_ code: FailureCode, _ trigger: BackgroundTrigger) -> Failure {
        Failure(classification: .init(domain: .system, code: code, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: trigger.scope)
    }
}
#endif
