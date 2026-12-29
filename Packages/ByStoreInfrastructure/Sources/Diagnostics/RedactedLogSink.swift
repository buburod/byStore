@_spi(PrivateStore) import ByStoreDomain
import Foundation
import OSLog

/// Both P19 and OSLog receive closed diagnostic metadata. The system sink uses only category and code.
public struct RedactedLogSink: DiagnosticLogPort {
    public enum NativeSignal: UInt16, Sendable {
        case started = 1
        case completed = 2
        case failed = 3
    }

    private let repository: DiagnosticsRepository
    private let emit: @Sendable (String) -> Void

    @_spi(PrivateStore)
    public init(repository: DiagnosticsRepository) {
        let logger = Logger(subsystem: "byStore", category: "diagnostics")
        self.init(repository: repository, emit: { logger.log("\($0, privacy: .public)") })
    }

    @_spi(PrivateStore)
    public init(repository: DiagnosticsRepository, emit: @escaping @Sendable (String) -> Void) {
        self.repository = repository
        self.emit = emit
    }

    /// Call synchronously at the callback boundary. The optional borrowed message is never decoded,
    /// dereferenced or captured.
    public static func nativeEvent(
        _ signal: NativeSignal, message _: UnsafePointer<CChar>?, operation: OperationIdentity, at occurredAt: Date
    ) throws -> SanitizedEvent {
        try SanitizedEvent(category: .operation, code: .init(rawValue: signal.rawValue),
            correlation: operation, occurredAt: occurredAt)
    }

    public func write(_ request: DiagnosticLogRequest) async throws -> CommitReceipt? {
        let receipt = try await repository.writeLog(request)
        if receipt?.certainty == .confirmed, !Task.isCancelled, case .append(let event) = request.change {
            emit("\(event.category.rawValue) \(event.code.rawValue)")
        }
        return receipt
    }
}
