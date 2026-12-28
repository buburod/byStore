import ByStoreDomain
import ByStoreWidgetShared
import ByStoreWorkflows
import Foundation

/// A callback URL wakes the app. Its parameters and source are not transfer
/// authority. The installed owner supplies the exact originally dispatched
/// request, current grant and protected reads for that pending operation.
struct BackupCallbackAdapter: Sendable {
    private typealias Transfer = HelperTransferDTO
    let intake: BackupResultCallback
    let request: HelperTransferDTO.Request
    let currentBinding: @Sendable () throws -> HelperTransferDTO.Binding
    let nowMilliseconds: @Sendable () -> UInt64
    let readCallback: @Sendable (BackupPlan) async throws -> Data?
    let readManifest: @Sendable (BackupPlan) async throws -> ArtifactRef

    func receive(_ signal: URL) async throws -> HelperReceipt {
        let isSuccess: Bool
        switch signal.absoluteString {
        case "bystore://appbackupresponse/success": isSuccess = true
        case "bystore://appbackupresponse/failure": isSuccess = false
        default: throw failure(.invalidInput)
        }
        try await intake.checkPending()
        try checkBinding()
        // A failure signal cannot decide whether a transfer took effect.
        guard isSuccess else { throw failure(.unknownOutcome) }
        let retained: Data?
        do { retained = try await readCallback(intake.plan) }
        catch { throw try readFailure(error) }
        try checkBinding()
        guard let bytes = retained else { throw failure(.unknownOutcome) }

        let wire: Transfer.Callback
        do { wire = try Transfer.decodeCallback(bytes) }
        catch { throw failure(.invalidInput) }
        let plan = intake.plan
        guard wire.binding == request.binding, wire.manifest.backupRecordID == request.backupRecordID else {
            throw failure(.staleGeneration)
        }

        let artifact: ArtifactRef
        do { artifact = try await readManifest(plan) }
        catch { throw try readFailure(error) }
        try checkBinding()
        guard artifact.id.kind.rawValue == "backup-manifest", artifact.byteCount == wire.manifest.byteCount,
              artifact.id.digest.digest.hex == wire.manifest.digest else { throw failure(.integrityFailure) }

        let response = HelperResponse(callbackID: wire.callbackID, operation: plan.operation, helperNonce: plan.helperNonce,
            backupID: BackupID(recordID: plan.reservedBackupRecordID,
                               manifestDigest: BackupManifestDigest(digest: artifact.id.digest.digest)),
            scope: plan.scope, generations: plan.generations, manifestReceipt: artifact)
        return try await intake.accept(response, revalidateIngress: checkBinding)
    }

    private func checkBinding() throws {
        if Task.isCancelled { throw failure(.cancelled) }
        let plan = intake.plan
        let binding = request.binding
        let action: Transfer.Action = plan.request.kind == .manual || plan.request.kind == .deactivate ? .backup : .restore
        guard request.version == Transfer.version, request.action == action,
              request.backupRecordID == plan.reservedBackupRecordID.rawValue,
              binding.installationID == plan.scope.installationID.rawValue,
              binding.operationID == plan.operation.operationID.rawValue, binding.attemptID == plan.operation.attemptID.rawValue,
              binding.nonce == plan.helperNonce, binding.transferRootID == plan.expectedTransferRootID,
              binding.helperBundleID == plan.helper.effectiveBundleID.rawValue, binding.helperVersion == plan.helper.version else {
            throw failure(.staleGeneration)
        }
        let current: Transfer.Binding
        do { current = try currentBinding() }
        catch { throw failure(.unavailable) }
        guard binding == current else { throw failure(.staleGeneration) }
        guard nowMilliseconds() < binding.expiresAtMilliseconds else { throw failure(.deadlineExceeded) }
    }

    private func readFailure(_ error: Error) throws -> Failure {
        try checkBinding()
        let plan = intake.plan
        if let typed = error as? Failure, typed.operationID == plan.operation.operationID,
           typed.attemptID == plan.operation.attemptID, typed.scope == plan.scope { return typed }
        return failure(error is CancellationError ? .cancelled : .persistenceFailure)
    }

    private func failure(_ code: FailureCode) -> Failure {
        let uncertain = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain
        switch code {
        case .cancelled, .deadlineExceeded: domain = .cancellation
        case .persistenceFailure: domain = .persistence
        case .unknownOutcome: domain = .application
        default: domain = .security
        }
        return Failure(classification: .init(domain: domain, code: code, phase: .observing,
            retry: uncertain ? .afterReconciliation : .never,
            effectCertainty: uncertain ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: intake.plan.operation.operationID, attemptID: intake.plan.operation.attemptID, scope: intake.plan.scope)
    }
}
