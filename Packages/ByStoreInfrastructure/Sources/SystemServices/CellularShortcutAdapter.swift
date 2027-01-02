import ByStoreDomain
import Foundation

/// Builds the supported Shortcuts request from an already validated M02 value.
/// A URL supplies neither launch authorization nor evidence of cellular state.
public enum CellularShortcutAdapter {
    public static func requestURL(for name: M14ShortcutName) throws -> URL {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: name.value)]
        guard let url = components.url else {
            throw Failure(classification: .init(domain: .system, code: .invalidInput,
                phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        return url
    }
}

#if os(iOS)
import UIKit
#endif

/// The host supplies its UIApplication. A timeout ends observation, never a
/// claim about the OS action. Each callback belongs to one local handoff.
@MainActor
public struct CellularShortcutLauncher: CellularShortcutClient {
    public typealias Open = @MainActor @Sendable (URL, @escaping @Sendable (Bool) -> Void) -> Void
    private let open: Open
    private let clock: any MonotonicClock

    public init(clock: any MonotonicClock, open: @escaping Open) {
        self.clock = clock
        self.open = open
    }

    #if os(iOS)
    public init(application: UIApplication, clock: any MonotonicClock) {
        self.init(clock: clock) { url, completion in
            application.open(url, options: [:], completionHandler: completion)
        }
    }
    #endif

    public func launch(_ name: M14ShortcutName, deadline: MonotonicDeadline,
                       authorized: @escaping @MainActor @Sendable () -> Bool) async -> CellularShortcutLaunch {
        guard let url = try? CellularShortcutAdapter.requestURL(for: name) else { return .notSubmitted }
        let reply = Reply()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let now = clock.now()
                guard !deadline.isExpired(at: now), authorized(), !Task.isCancelled else {
                    continuation.resume(returning: .notSubmitted)
                    return
                }
                reply.continuation = continuation
                reply.timer = Task {
                    do { try await Task.sleep(nanoseconds: deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds) }
                    catch { return }
                    reply.finish(.unknown)
                }
                open(url) { [clock] accepted in
                    Task { @MainActor in
                        reply.finish(deadline.isExpired(at: clock.now()) ? .unknown : accepted ? .acknowledged : .declined)
                    }
                }
            }
        } onCancel: { Task { @MainActor in reply.finish(.unknown) } }
    }

    @MainActor
    private final class Reply {
        var continuation: CheckedContinuation<CellularShortcutLaunch, Never>?
        var timer: Task<Void, Never>?

        func finish(_ launch: CellularShortcutLaunch) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            continuation.resume(returning: launch)
        }
    }
}
