import ByStoreDomain

/// M11 forgets a local record only after exact foreground consent. This workflow has no
/// device, backup deletion, or protected-file removal port.
public struct RemoveTrackedRecord: Sendable {
    public typealias ReadRecord = @Sendable (
        InstalledAppID, Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> InstalledApplicationRecord?
    public typealias Commit = @Sendable (ForgetRecordIntent, AppDecisionApproval) async throws -> JournalReceipt

    private let clock: any MonotonicClock
    private let decisions: any DecisionPort
    private let readRecord: ReadRecord
    private let commit: Commit

    public init(clock: any MonotonicClock, decisions: any DecisionPort, readRecord: @escaping ReadRecord,
                commit: @escaping Commit) {
        self.clock = clock
        self.decisions = decisions
        self.readRecord = readRecord
        self.commit = commit
    }

    public func execute(_ intent: ForgetRecordIntent) async throws -> JournalReceipt {
        do {
            return try await perform(intent)
        } catch is CancellationError {
            throw intent.failure(.cancelled)
        } catch {
            let operation = intent.operation
            let scope = intent.selection.scope
            let failure = Failure.normalized(error, as: intent.failure(.unavailable).classification,
                operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
            guard failure.operationID.map({ $0 == operation.operationID }) ?? true,
                  failure.attemptID.map({ $0 == operation.attemptID }) ?? true,
                  failure.scope.map({ $0 == scope }) ?? true else { throw intent.failure(.staleGeneration) }
            throw Failure(classification: failure.classification, operationID: operation.operationID,
                          attemptID: operation.attemptID, scope: scope, backendCode: failure.backendCode)
        }
    }

    private func perform(_ intent: ForgetRecordIntent) async throws -> JournalReceipt {
        try check(intent)
        let selection = intent.selection
        let current = try await readRecord(intent.expectedRecord.installedApplicationID, selection.scope,
                                           selection.generations, selection.deadline)
        try check(intent)
        guard let record = current else { throw intent.failure(.unavailable) }
        try intent.validate(record)
        let answer = try await decisions.request(ForgetRecordPrompt(intent: intent), interaction: selection.interactionPolicy)
        try check(intent)
        let approval = try AppDecisionApproval(request: intent.decision, answer: answer)
        try intent.validate(approval, at: clock.now())
        // The store revalidates the record and decision under its writer gate. Once it
        // returns a receipt, cancellation cannot erase a committed or uncertain outcome.
        return try await commit(intent, approval)
    }

    private func check(_ intent: ForgetRecordIntent) throws {
        if Task.isCancelled { throw intent.failure(.cancelled) }
        if intent.plan.deadline.isExpired(at: clock.now()) { throw intent.failure(.deadlineExceeded) }
    }
}
