import ByStoreDomain
import Darwin
import Foundation

/// A one-shot, bounded GET. The serial URLSession delegate owns the descriptor until
/// terminal delivery. A cancelled or short response cannot publish a partial original.
final class ArtifactHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let input: AcquisitionSpec
    private let policy: AcquisitionPolicy
    private let limit: UInt64
    private let clock: any MonotonicClock
    private let deadline: MonotonicDeadline
    private let protocolClasses: [AnyClass]
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var descriptor: Int32 = -1
    private var redirects: UInt8 = 0
    private var received: UInt64 = 0
    private var responseLength: UInt64?
    private var acceptedResponse = false
    private var failed: Failure?
    private var cancelled = false

    init(input: AcquisitionSpec, policy: AcquisitionPolicy, limit: UInt64, clock: any MonotonicClock,
         deadline: MonotonicDeadline, protocolClasses: [AnyClass]) {
        self.input = input
        self.policy = policy
        self.limit = limit
        self.clock = clock
        self.deadline = deadline
        self.protocolClasses = protocolClasses
    }

    /// Takes ownership of output even if the request is cancelled before dispatch.
    func receive(_ url: URL, to output: Int32) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        let now = clock.now().uptimeNanoseconds
        guard now < deadline.instant.uptimeNanoseconds else {
            _ = close(output)
            throw acquisitionFailure(.deadlineExceeded, input)
        }
        let seconds = TimeInterval(deadline.instant.uptimeNanoseconds - now) / 1_000_000_000
        config.timeoutIntervalForResource = seconds
        config.timeoutIntervalForRequest = seconds
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if cancelled || Task.isCancelled {
                        _ = close(output)
                        result.resume(throwing: acquisitionFailure(.cancelled, input))
                        return
                    }
                    descriptor = output
                    continuation = result
                    let download = session.dataTask(with: request(for: url))
                    task = download
                    download.resume()
                }
            }
        } onCancel: {
            self.lock.withLock {
                self.cancelled = true
                self.task?.cancel()
            }
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest proposed: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let next: URLRequest? = lock.withLock {
            do {
                try check()
                guard redirects < policy.maximumRedirects, let url = proposed.url,
                      response.url?.scheme?.lowercased() != "https" || url.scheme?.lowercased() == "https" else {
                    throw acquisitionFailure(.userRejected, input)
                }
                let redirected = try AcquisitionSpec(download: input.download, operation: input.operation, scope: input.scope,
                    generations: input.generations, source: .remote(url), expectedDigest: input.expectedDigest,
                    expectedByteCount: input.expectedByteCount, releaseID: input.releaseID, deadline: deadline)
                try redirected.validate(policy: policy, operation: input.operation, scope: input.scope,
                    generations: input.generations, at: clock.now())
                redirects += 1
                return request(for: url)
            } catch {
                failed = (error as? Failure) ?? acquisitionFailure(.invalidInput, input)
                return nil
            }
        }
        completionHandler(next)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let disposition: URLSession.ResponseDisposition = lock.withLock {
            do {
                try check()
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
                      http.value(forHTTPHeaderField: "Content-Range") == nil else {
                    throw acquisitionFailure(.transportFailure, input)
                }
                if let length = http.value(forHTTPHeaderField: "Content-Length") {
                    guard let count = UInt64(length), (1...limit).contains(count) else {
                        throw acquisitionFailure(.invalidInput, input)
                    }
                    guard input.expectedByteCount.map({ $0 == count }) ?? true else {
                        throw acquisitionFailure(.integrityFailure, input)
                    }
                    responseLength = count
                }
                acceptedResponse = true
                return .allow
            } catch {
                failed = (error as? Failure) ?? acquisitionFailure(.transportFailure, input)
                return .cancel
            }
        }
        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            do {
                try check()
                guard acceptedResponse, failed == nil, descriptor >= 0 else {
                    throw failed ?? acquisitionFailure(.transportFailure, input)
                }
                let (next, overflow) = received.addingReportingOverflow(UInt64(data.count))
                guard !overflow, next <= limit else { throw acquisitionFailure(.invalidInput, input) }
                guard responseLength.map({ next <= $0 }) ?? true,
                      input.expectedByteCount.map({ next <= $0 }) ?? true else {
                    throw acquisitionFailure(.integrityFailure, input)
                }
                try ArchiveStageWriter.writeAll(data, to: descriptor, checkpoint: check)
                received = next
            } catch {
                failed = (error as? Failure) ?? acquisitionFailure(.persistenceFailure, input)
                dataTask.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            guard let continuation else { return }
            self.continuation = nil
            self.task = nil
            let synced = descriptor >= 0 && fsync(descriptor) == 0
            let closed = descriptor >= 0 && close(descriptor) == 0
            descriptor = -1
            do {
                if let failed { throw failed }
                try check()
                if let error {
                    throw acquisitionFailure((error as? URLError)?.code == .timedOut ? .deadlineExceeded : .transportFailure, input)
                }
                guard acceptedResponse, received > 0 else { throw acquisitionFailure(.transportFailure, input) }
                guard responseLength.map({ $0 == received }) ?? true,
                      input.expectedByteCount.map({ $0 == received }) ?? true else {
                    throw acquisitionFailure(.integrityFailure, input)
                }
                guard synced, closed else { throw acquisitionFailure(.persistenceFailure, input) }
                continuation.resume()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private func check() throws {
        if cancelled { throw acquisitionFailure(.cancelled, input) }
        guard !deadline.isExpired(at: clock.now()) else { throw acquisitionFailure(.deadlineExceeded, input) }
    }
}
