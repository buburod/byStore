import ByStoreDomain
import Foundation

/// Anonymous retrieval of SideStore's discovery feed. The reader delivers candidate bytes;
/// only M09 validation and the scoped writer can publish an observation.
public struct SourceDiscoveryHTTPReader: SourceDiscoveryReader {
    private static let endpoint = "https://sidestore.io/default-sources"
    private static let timeout: TimeInterval = 3

    private let cache: URLCache
    private let clock: any MonotonicClock
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration

    public init(clock: any MonotonicClock = ProtectedFileSystemClock()) {
        self.init(clock: clock, makeConfiguration: { .ephemeral })
    }

    init(clock: any MonotonicClock, makeConfiguration: @escaping @Sendable () -> URLSessionConfiguration) {
        cache = URLCache(memoryCapacity: Int(FetchPolicy.maximumResponseBytes), diskCapacity: 0, diskPath: nil)
        self.clock = clock
        self.makeConfiguration = makeConfiguration
    }

    public func readDiscoveryFeed(bypassingCache: Bool, deadline: MonotonicDeadline) async throws -> Data {
        guard let url = URL(string: Self.endpoint) else { throw discoveryHTTPFailure(.invariantViolation) }
        let now = clock.now()
        try check(deadline, at: now)
        let remaining = Double(deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        let timeout = min(Self.timeout, remaining)
        let policy: URLRequest.CachePolicy = bypassingCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        let configuration = makeConfiguration()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = bypassingCache ? nil : cache
        configuration.requestCachePolicy = policy
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: DiscoveryRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            var request = URLRequest(url: url, cachePolicy: policy, timeoutInterval: timeout)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            try check(deadline, at: clock.now())
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let finalURL = http.url, Self.accepts(finalURL) else { throw discoveryHTTPFailure(.transportFailure) }
            let maximum = Int(FetchPolicy.maximumResponseBytes)
            guard response.expectedContentLength <= maximum else { throw discoveryHTTPFailure(.invalidInput) }
            var body = Data()
            if response.expectedContentLength > 0 { body.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in bytes {
                guard body.count < maximum else { throw discoveryHTTPFailure(.invalidInput) }
                if body.count.isMultiple(of: 4_096) { try check(deadline, at: clock.now()) }
                body.append(byte)
            }
            try check(deadline, at: clock.now())
            return body
        } catch let failure as Failure {
            throw failure
        } catch {
            try check(deadline, at: clock.now())
            if (error as? URLError)?.code == .timedOut { throw discoveryHTTPFailure(.deadlineExceeded) }
            throw discoveryHTTPFailure(.transportFailure)
        }
    }

    fileprivate static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (try? SourceURLIdentity(normalizing: url)) != nil
    }

    private func check(_ deadline: MonotonicDeadline, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw discoveryHTTPFailure(.cancelled) }
        if deadline.isExpired(at: now) { throw discoveryHTTPFailure(.deadlineExceeded) }
    }
}

private final class DiscoveryRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = FetchPolicy.maximumRedirects

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let next: URLRequest? = lock.withLock {
            guard remaining > 0, let url = request.url, SourceDiscoveryHTTPReader.accepts(url) else { return nil }
            remaining -= 1
            var result = URLRequest(url: url, cachePolicy: request.cachePolicy, timeoutInterval: request.timeoutInterval)
            result.setValue("application/json", forHTTPHeaderField: "Accept")
            return result
        }
        completionHandler(next)
    }
}

private func discoveryHTTPFailure(_ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .transport,
        code: code, phase: .acquiring, retry: code == .transportFailure ? .safeRead : .never,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: code == .transportFailure ? .retrySafeRead : .none))
}
