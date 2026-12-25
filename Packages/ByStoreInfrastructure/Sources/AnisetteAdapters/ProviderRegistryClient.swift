import ByStoreDomain
import Foundation

/// Anonymous, bounded list retrieval. Returned bytes are a candidate for M04 validation.
public struct ProviderRegistryClient: ProviderListReader {
    private let clock: any MonotonicClock
    private let makeConfiguration: @Sendable () -> URLSessionConfiguration

    public init(clock: any MonotonicClock) {
        self.init(clock: clock, makeConfiguration: { .ephemeral })
    }

    init(clock: any MonotonicClock, makeConfiguration: @escaping @Sendable () -> URLSessionConfiguration) {
        self.clock = clock
        self.makeConfiguration = makeConfiguration
    }

    public func readList(at endpoint: ProviderRegistryEndpoint, deadline: MonotonicDeadline) async throws -> Data {
        guard let url = URL(string: endpoint.canonicalASCII), url.absoluteString == endpoint.canonicalASCII,
              Self.isHTTPSRegistryURL(url) else {
            throw Self.failure(.invalidInput)
        }
        let now = clock.now()
        try check(deadline, at: now)
        let remaining = deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let timeout = Double(remaining) / 1_000_000_000
        let configuration = makeConfiguration()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let redirects = RegistryRedirects()
        let session = URLSession(configuration: configuration, delegate: redirects, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            try check(deadline, at: clock.now())
            guard let http = response as? HTTPURLResponse,
                  let responseURL = http.url,
                  Self.isHTTPSRegistryURL(responseURL) else {
                throw Self.failure(.integrityFailure)
            }
            guard (200...299).contains(http.statusCode) else {
                throw Self.failure((300...399).contains(http.statusCode) ? .userRejected : .backendFailure)
            }

            let maximumBytes = Int(ConfigurationArtifactReadRequest.maximumCandidateBytes)
            guard response.expectedContentLength <= maximumBytes else { throw Self.failure(.invalidInput) }
            var body = Data()
            if response.expectedContentLength > 0 {
                body.reserveCapacity(Int(response.expectedContentLength))
            }
            for try await byte in bytes {
                guard body.count < maximumBytes else { throw Self.failure(.invalidInput) }
                if body.count.isMultiple(of: 4_096) { try check(deadline, at: clock.now()) }
                body.append(byte)
            }
            try check(deadline, at: clock.now())
            return body
        } catch let failure as Failure {
            throw failure
        } catch {
            try check(deadline, at: clock.now())
            if (error as? URLError)?.code == .timedOut { throw Self.failure(.deadlineExceeded) }
            throw Self.failure(.backendFailure)
        }
    }

    fileprivate static func isHTTPSRegistryURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let endpoint = try? ProviderRegistryEndpoint(url.absoluteString) else { return false }
        return endpoint.canonicalASCII == url.absoluteString
    }

    private func check(_ deadline: MonotonicDeadline, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw Self.failure(.cancelled) }
        if deadline.isExpired(at: now) { throw Self.failure(.deadlineExceeded) }
    }

    private static func failure(_ code: FailureCode) -> Failure {
        let cancelled = code == .cancelled
        let denied = code == .integrityFailure || code == .userRejected || code == .invalidInput
        return Failure(classification: FailureClassification(
            domain: cancelled ? .cancellation : (denied ? .security : .transport),
            code: code, phase: .acquiring, retry: code == .backendFailure ? .safeRead : .never,
            effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none
        ))
    }
}

/// Redirects carry only anonymous GET headers and obey the existing network redirect limit.
final class RegistryRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 5

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let approved: URLRequest? = lock.withLock {
            guard remaining > 0, let url = request.url, ProviderRegistryClient.isHTTPSRegistryURL(url) else {
                return nil
            }
            remaining -= 1
            var next = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                  timeoutInterval: request.timeoutInterval)
            next.httpMethod = "GET"
            next.setValue("application/json", forHTTPHeaderField: "Accept")
            return next
        }
        completionHandler(approved)
    }
}
