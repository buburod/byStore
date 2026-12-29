import Foundation

/// A request to review the exact installation-wide revision before maintenance or export.
public struct DatabaseMaintenanceRequest: Hashable, Sendable, CustomDebugStringConvertible {
    public let revision: StoreRevision
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let deadline: MonotonicDeadline

    public init(revision: StoreRevision, operation: OperationIdentity, context: FrozenContext,
                deadline: MonotonicDeadline) throws {
        guard try revision.scope == Scope(installationID: revision.scope.installationID),
              context.scope == revision.scope, revision.generations == ContextGenerations(),
              context.generations == revision.generations, context.operationID == operation.operationID,
              operation.requestID != nil, context.interactionPolicy == .foreground else {
            throw Self.failure(.invalidInput, operation, revision.scope)
        }
        self.revision = revision
        self.operation = operation
        self.context = context
        self.deadline = deadline
    }

    public func validate(wallNow: Date, now: MonotonicInstant) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, operation, revision.scope) }
        guard !deadline.isExpired(at: now), !context.isExpired(at: wallNow) else {
            throw Self.failure(.deadlineExceeded, operation, revision.scope)
        }
    }

    public var debugDescription: String { "DatabaseMaintenanceRequest(<redacted>)" }

    static func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: .validating, retry: code == .cancelled ? .newAttempt : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}

/// An opaque, owner-verified recovery image and the decision specific to that image.
public struct DatabaseRecreationReview: Hashable, Sendable, CustomDebugStringConvertible {
    public let request: DatabaseMaintenanceRequest
    public let imageDigest: SHA256Digest
    public let decision: DecisionRequest

    @_spi(PrivateStore)
    public init(request: DatabaseMaintenanceRequest, imageDigest: SHA256Digest, decisionID: DecisionID) throws {
        self.request = request
        self.imageDigest = imageDigest
        decision = try DecisionRequest(id: decisionID, operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, generations: request.context.generations,
            deadline: request.deadline, choices: [.approve, .reject])
    }

    public var debugDescription: String { "DatabaseRecreationReview(<redacted>)" }
}

/// Separate from the bounded, sanitized P19 DiagnosticExport.
public struct DatabaseImageExport: Hashable, Sendable, CustomDebugStringConvertible {
    public let request: DatabaseMaintenanceRequest
    public let protection: ExportProtection
    public let maximumBytes: UInt64

    public init(request: DatabaseMaintenanceRequest, protection: ExportProtection,
                maximumBytes: UInt64 = DiagnosticExport.maximumByteCount) throws {
        guard protection.owner == .diagnostics, protection.purpose == .databaseImageExport,
              protection.format == .databaseImage, protection.mode == .encrypted,
              protection.explicitConsent, !protection.requiresPassphrase, protection.passphrase == nil,
              (1...DiagnosticExport.maximumByteCount).contains(maximumBytes) else {
            throw DatabaseMaintenanceRequest.failure(.invalidInput, request.operation, request.context.scope)
        }
        self.request = request
        self.protection = protection
        self.maximumBytes = maximumBytes
    }

    public var debugDescription: String { "DatabaseImageExport(<redacted>)" }
}

/// M17 prepares, authorizes and executes recreation. M18 presents the exact review.
public protocol DatabaseMaintenancePort: Sendable {
    func reviewRecreation(_ request: DatabaseMaintenanceRequest) async throws -> DatabaseRecreationReview
    func authorizeRecreation(_ review: DatabaseRecreationReview, answer: DecisionAnswer) async throws
    func exportImage(_ request: DatabaseImageExport, handoffID: UUID) async throws -> ExportLease
}
