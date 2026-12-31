@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// A one-shot, anonymous source request. M09 validates and commits the resulting feed.
@_spi(PrivateStore)
public struct CatalogFeedHTTPReader: Sendable {
    public struct Response: Sendable, CustomStringConvertible {
        public let body: Data?
        public let finalURL: URL
        public let redirects: [SourceRedirectEvidence]
        public let validators: CatalogHTTPValidators?

        public var description: String { "CatalogFeedHTTPReader.Response(<redacted>)" }
    }

    private let clock: any MonotonicClock

    public init(clock: any MonotonicClock) {
        self.clock = clock
    }

    public func read(_ original: URL, policy: FetchPolicy, admittedFinal: SourceURLIdentity? = nil,
                     validators: CatalogHTTPValidators? = nil) async throws -> Response {
        let context = policy.context
        try check(context, at: clock.now())
        let source = try SourceURLIdentity(normalizing: original)
        guard let url = source.requestURL else { throw failure(.invalidInput, context) }
        let now = clock.now().uptimeNanoseconds
        guard context.deadline.instant.uptimeNanoseconds > now else { throw failure(.deadlineExceeded, context) }
        let timeout = Double(context.deadline.instant.uptimeNanoseconds - now) / 1_000_000_000
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let redirects = RedirectReader(source: source, limit: policy.redirectLimit, confirmed: admittedFinal,
            validators: policy.responseCachingDisabled ? nil : validators, timeout: timeout)
        let session = URLSession(configuration: config, delegate: redirects, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: redirects.request(url, identity: source))
            try check(context, at: clock.now())
            guard let http = response as? HTTPURLResponse, let finalURL = http.url else {
                throw failure(.transportFailure, context)
            }
            let final = try SourceURLIdentity(normalizing: finalURL)
            let hops = try redirects.finish(final, context: context)
            guard admittedFinal.map({ $0 == final }) ?? true else { throw failure(.staleGeneration, context) }
            let headers = policy.responseCachingDisabled ? nil : try CatalogHTTPValidators(
                entityTag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
            if http.statusCode == 304, admittedFinal != nil, !policy.responseCachingDisabled,
               let validators, validators.entityTag != nil || validators.lastModified != nil {
                return .init(body: nil, finalURL: finalURL, redirects: hops, validators: headers)
            }
            guard http.statusCode == 200,
                  response.expectedContentLength < 0 || UInt64(response.expectedContentLength) <= policy.responseByteLimit else {
                throw failure(.transportFailure, context)
            }
            var body = Data()
            if response.expectedContentLength > 0 { body.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in bytes {
                guard UInt64(body.count) < policy.responseByteLimit else { throw failure(.invalidInput, context) }
                if body.count.isMultiple(of: 4_096) { try check(context, at: clock.now()) }
                body.append(byte)
            }
            try check(context, at: clock.now())
            return .init(body: body, finalURL: finalURL, redirects: hops, validators: headers)
        } catch let error as Failure {
            throw error
        } catch {
            try check(context, at: clock.now())
            throw failure((error as? URLError)?.code == .timedOut ? .deadlineExceeded : .transportFailure, context)
        }
    }

    private func check(_ context: CatalogRequestContext, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        if context.deadline.isExpired(at: now) { throw failure(.deadlineExceeded, context) }
    }
}

private final class RedirectReader: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let confirmed: SourceURLIdentity?
    private let validators: CatalogHTTPValidators?
    private let timeout: TimeInterval
    private let limit: UInt8
    private var current: SourceURLIdentity
    private var visited: Set<SourceURLIdentity>
    private var evidence: [SourceRedirectEvidence] = []
    private var refused = false

    init(source: SourceURLIdentity, limit: UInt8, confirmed: SourceURLIdentity?,
         validators: CatalogHTTPValidators?, timeout: TimeInterval) {
        current = source
        visited = [source]
        self.limit = limit
        self.confirmed = confirmed
        self.validators = validators
        self.timeout = timeout
    }

    func request(_ url: URL, identity: SourceURLIdentity) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if identity == confirmed {
            request.setValue(validators?.entityTag, forHTTPHeaderField: "If-None-Match")
            request.setValue(validators?.lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest proposed: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let next: URLRequest? = lock.withLock {
            guard !refused, evidence.count < Int(limit), [301, 302, 303, 307, 308].contains(response.statusCode),
                  let url = proposed.url, let to = try? SourceURLIdentity(normalizing: url),
                  let origin = response.url, let from = try? SourceURLIdentity(normalizing: origin), from == current,
                  from.requestURL?.scheme != "https" || to.requestURL?.scheme == "https",
                  !visited.contains(to), let normalized = to.requestURL,
                  let hop = try? SourceRedirectEvidence(from: from, to: to, statusCode: UInt16(response.statusCode)) else {
                refused = true
                return nil
            }
            evidence.append(hop)
            visited.insert(to)
            current = to
            return request(normalized, identity: to)
        }
        completionHandler(next)
    }

    func finish(_ final: SourceURLIdentity, context: CatalogRequestContext) throws -> [SourceRedirectEvidence] {
        try lock.withLock {
            guard !refused, current == final else { throw failure(.invalidInput, context) }
            return evidence
        }
    }
}

private func failure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .transport,
        code: code, phase: .acquiring, retry: code == .transportFailure ? .safeRead : .never,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: code == .transportFailure ? .retrySafeRead : .none),
        operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
}
