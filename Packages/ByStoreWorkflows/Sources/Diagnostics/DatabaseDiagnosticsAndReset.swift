import ByStoreDomain
import Foundation

/// Presents the M17 recovery review and keeps P19 history clearing a separate operation.
public struct DatabaseDiagnosticsAndReset: Sendable {
    private let maintenance: any DatabaseMaintenancePort
    private let history: ErrorHistoryAndRefreshAttempts

    public init(maintenance: any DatabaseMaintenancePort, history: ErrorHistoryAndRefreshAttempts) {
        self.maintenance = maintenance
        self.history = history
    }

    public func scheduleRecreation(
        _ request: DatabaseMaintenanceRequest,
        confirm: @Sendable (DatabaseRecreationReview) async throws -> DecisionAnswer
    ) async throws -> DatabaseRecreationReview {
        let review = try await maintenance.reviewRecreation(request)
        let answer = try await confirm(review)
        try await maintenance.authorizeRecreation(review, answer: answer)
        return review
    }

    public func exportImage(_ request: DatabaseImageExport, handoffID: UUID) async throws -> ExportLease {
        try await maintenance.exportImage(request, handoffID: handoffID)
    }

    public func clearRefreshAttempts(
        reviewed: DiagnosticHistorySnapshot, context: FrozenContext, operation: OperationIdentity,
        deadline: MonotonicDeadline,
        confirm: @Sendable (DiagnosticHistorySelection, MaintenanceRequest, DecisionRequest) async throws -> DecisionAnswer
    ) async throws -> CommitReceipt? {
        try await history.clear(.refreshAttempts, reviewed: reviewed, context: context,
                                operation: operation, deadline: deadline, confirm: confirm)
    }
}
