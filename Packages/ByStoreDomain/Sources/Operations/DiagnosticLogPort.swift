import Foundation

/// A P19 log change contains only the closed metadata accepted by CON-M18.
public struct DiagnosticLogRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Change: Sendable {
        case append(SanitizedEvent)
        case rotate
    }

    public let change: Change
    public let context: FrozenContext
    public let operation: OperationIdentity
    public let batchID: UUID
    public let deadline: MonotonicDeadline

    public init(change: Change, context: FrozenContext, operation: OperationIdentity, batchID: UUID,
                deadline: MonotonicDeadline) throws {
        let matchesEvent: Bool
        switch change {
        case .append(let event): matchesEvent = event.correlation == operation
        case .rotate: matchesEvent = true
        }
        guard context.operationID == operation.operationID, matchesEvent else {
            throw Failure(classification: .init(domain: .application, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: operation.operationID, attemptID: operation.attemptID, scope: context.scope)
        }
        self.change = change
        self.context = context
        self.operation = operation
        self.batchID = batchID
        self.deadline = deadline
    }

    public var description: String { "DiagnosticLogRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol DiagnosticLogPort: Sendable {
    /// Returns nil for a rotation of an empty segment.
    func write(_ request: DiagnosticLogRequest) async throws -> CommitReceipt?
}

/// The current and immediately previous segments share one revisioned P19 row.
@_spi(PrivateStore)
public struct DiagnosticLogWindow: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let segmentCapacity = 128

    public let current: [SanitizedEvent]
    public let previous: [SanitizedEvent]

    public init(current: [SanitizedEvent] = [], previous: [SanitizedEvent] = []) throws {
        guard current.count <= Self.segmentCapacity, previous.count <= Self.segmentCapacity else {
            throw Failure(classification: .init(domain: .persistence, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        self.current = current
        self.previous = previous
    }

    public func applying(_ change: DiagnosticLogRequest.Change) throws -> Self {
        switch change {
        case .rotate:
            return current.isEmpty ? self : try Self(previous: current)
        case .append(let event):
            if current.count == Self.segmentCapacity {
                return try Self(current: [event], previous: current)
            }
            return try Self(current: current + [event], previous: previous)
        }
    }

    public var description: String { "DiagnosticLogWindow(<redacted>)" }
    public var debugDescription: String { description }
}
