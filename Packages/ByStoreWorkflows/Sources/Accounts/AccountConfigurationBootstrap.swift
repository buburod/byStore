@_spi(AccountTransfer) import ByStoreDomain

/// M03 decides whether to offer the captured startup account file. M12 owns
/// protected staging, and only the exact M17 publication can suppress it.
@_spi(AccountTransfer)
public struct AccountConfigurationBootstrap: Sendable {
    public struct CapturedFile: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let artifact: ArtifactRef
        public let operation: OperationIdentity
        public let scope: Scope
        public let generations: ContextGenerations
        public let format: AccountTransferFormat
        public let deadline: MonotonicDeadline

        public init(
            artifact: ArtifactRef, operation: OperationIdentity, scope: Scope, generations: ContextGenerations,
            format: AccountTransferFormat, deadline: MonotonicDeadline
        ) {
            self.artifact = artifact
            self.operation = operation
            self.scope = scope
            self.generations = generations
            self.format = format
            self.deadline = deadline
        }

        public var digest: SHA256Digest { artifact.id.digest.digest }
        public var description: String { "AccountConfigurationBootstrap.CapturedFile(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Discovery: Equatable, Sendable {
        case missing
        case alreadyPublished
        case review(CapturedFile)
    }

    public enum Admission: Equatable, Sendable {
        case alreadyPublished
        case retained(AccountTransferStatus)
    }

    private let transfers: AccountTransferCoordinator
    private let clock: any MonotonicClock
    private let wasPublished: @Sendable (SHA256Digest, Scope) async throws -> Bool
    private let revalidateSource: @Sendable (CapturedFile, MonotonicDeadline) async throws -> Void

    public init(
        transfers: AccountTransferCoordinator, clock: any MonotonicClock,
        wasPublished: @escaping @Sendable (SHA256Digest, Scope) async throws -> Bool,
        revalidateSource: @escaping @Sendable (CapturedFile, MonotonicDeadline) async throws -> Void
    ) {
        self.transfers = transfers
        self.clock = clock
        self.wasPublished = wasPublished
        self.revalidateSource = revalidateSource
    }

    /// The startup file reader supplies immutable, protected metadata. This
    /// check needs neither a passphrase nor an import attempt in the journal.
    public func discover(_ file: CapturedFile?) async throws -> Discovery {
        guard let file else { return .missing }
        do {
            return try await published(file, deadline: file.deadline) ? .alreadyPublished : .review(file)
        } catch { throw normalized(error, file: file, fallback: .unavailable) }
    }

    /// Entered after the user picks the offered file. Existing durable staging is
    /// reconciled by its original input. Publication remains an explicit M12
    /// action with the existing M03/M04/M06 authorizations.
    public func stage(
        _ file: CapturedFile, using input: ProtectedTransferInput,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> Admission {
        let deadline = MonotonicDeadline(instant: min(input.deadline.instant, file.deadline.instant))
        do {
            try checkpoint(file, deadline)
            guard input.deadline.instant <= file.deadline.instant else { throw failure(.invalidInput, file) }
            try input.validate(operation: file.operation, scope: file.scope, generations: file.generations, at: clock.now())
            if try await published(file, deadline: deadline) { return .alreadyPublished }
            if let prior = try await transfers.reconcileStage(input, deadline: deadline) {
                try await checkSource(file, deadline)
                try requireExact(prior, file)
                if prior.phase == .published {
                    guard try await published(file, deadline: deadline) else { throw failure(.unknownOutcome, file) }
                    return .alreadyPublished
                }
                return .retained(prior)
            }
            try await checkSource(file, deadline)
        } catch { throw normalized(error, file: file, fallback: .unavailable) }

        let retained: AccountTransferStatus
        do {
            retained = try await transfers.stage(input, format: file.format) { request in
                try await checkSource(file, deadline)
                guard case .artifact(let digest, _) = request.subject, digest == file.digest else {
                    throw failure(.integrityFailure, file)
                }
                let answer = try await decisions(request)
                try await checkSource(file, deadline)
                return answer
            }
        } catch { throw normalized(error, file: file, fallback: .unknownOutcome) }

        do {
            try await checkSource(file, deadline)
            try requireExact(retained, file)
            return .retained(retained)
        } catch { throw failure(.unknownOutcome, file) }
    }

    private func published(_ file: CapturedFile, deadline: MonotonicDeadline) async throws -> Bool {
        try await checkSource(file, deadline)
        let result = try await wasPublished(file.digest, file.scope)
        try await checkSource(file, deadline)
        return result
    }

    private func requireExact(_ status: AccountTransferStatus, _ file: CapturedFile) throws {
        guard status.reference.digest == file.digest else { throw failure(.integrityFailure, file) }
    }

    private func checkSource(_ file: CapturedFile, _ deadline: MonotonicDeadline) async throws {
        try checkpoint(file, deadline)
        try await revalidateSource(file, deadline)
        try checkpoint(file, deadline)
    }

    private func checkpoint(_ file: CapturedFile, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, file) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, file) }
    }

    private func normalized(_ error: Error, file: CapturedFile, fallback: FailureCode) -> Failure {
        if error is CancellationError, fallback != .unknownOutcome { return failure(.cancelled, file) }
        guard let typed = error as? Failure,
              typed.operationID.map({ $0 == file.operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == file.operation.attemptID }) ?? true,
              typed.scope.map({ $0 == file.scope }) ?? true else { return failure(fallback, file) }
        return Failure(classification: typed.classification, operationID: file.operation.operationID,
                       attemptID: file.operation.attemptID, scope: file.scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode, _ file: CapturedFile) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .persistence
        return Failure(classification: .init(domain: domain, code: code, phase: unknown ? .committing : .validating,
            retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: file.operation.operationID, attemptID: file.operation.attemptID, scope: file.scope)
    }
}
