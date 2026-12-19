import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

/// The real codec and owner fences are exercised by the infrastructure suite.
final class BSTIDN0012Tests: XCTestCase {
    func testProtectedCopyRequiresItsOwnPurposeAndReceipt() async throws {
        let (request, protection) = try fixture()
        let owner = CopyWorkflowOwner(mode: .success)
        let result = await PrivateKeyInspectionAndEditing(identities: owner, clock: CopyWorkflowClock())
            .copy(request, protection: protection, interaction: .foreground)
        guard case .delivered(let receipt) = result else { return XCTFail("Expected protected delivery") }
        XCTAssertEqual(receipt.purpose, .protectedKeyCopy)
        XCTAssertEqual(receipt.identity, request.identity)
        XCTAssertEqual(receipt.operation, request.operation)
        XCTAssertEqual(receipt.recipientID, request.recipientID)
        let calls = await owner.calls
        XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        XCTAssertFalse(String(reflecting: result).contains(request.recipientID.uuidString))
    }

    func testWrongPurposeAndProtectionNeverReachOwner() async throws {
        let (copy, protection) = try fixture()
        let (export, exportProtection) = try fixture(purpose: .portableExport)
        for (request, policy) in [(copy, exportProtection), (export, protection)] {
            let owner = CopyWorkflowOwner(mode: .success)
            let result = await PrivateKeyInspectionAndEditing(identities: owner, clock: CopyWorkflowClock())
                .copy(request, protection: policy, interaction: .foreground)
            guard case .rejected(let failure) = result else { return XCTFail("Wrong purpose accepted") }
            XCTAssertEqual(failure.code, .invalidInput)
            let calls = await owner.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testCancellationExpiryAndUncertainOutcomes() async throws {
        let (request, protection) = try fixture()
        let owner = CopyWorkflowOwner(mode: .success)
        let expired = await PrivateKeyInspectionAndEditing(identities: owner, clock: CopyWorkflowClock(now: 1_000))
            .copy(request, protection: protection, interaction: .foreground)
        guard case .rejected(let expiry) = expired else { return XCTFail("Expected expiry") }
        XCTAssertEqual(expiry.code, .deadlineExceeded)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PrivateKeyInspectionAndEditing(identities: owner, clock: CopyWorkflowClock())
                .copy(request, protection: protection, interaction: .foreground)
        }
        guard case .rejected(let cancelled) = await task.value else { return XCTFail("Expected cancellation") }
        XCTAssertEqual(cancelled.code, .cancelled)
        let calls = await owner.calls
        XCTAssertTrue(calls.isEmpty)
        for code in [FailureCode.partialEffect, .unknownOutcome, .userRejected] {
            let failing = CopyWorkflowOwner(mode: .failure(code))
            let result = await PrivateKeyInspectionAndEditing(identities: failing, clock: CopyWorkflowClock())
                .copy(request, protection: protection, interaction: .foreground)
            switch result {
            case .reconciliationRequired(let failure):
                XCTAssertNotEqual(code, .userRejected)
                XCTAssertEqual(failure.code, code)
            case .rejected(let failure):
                XCTAssertEqual(code, .userRejected)
                XCTAssertEqual(failure.code, code)
            case .delivered: XCTFail("Failure cannot confirm delivery")
            }
            let calls = await failing.calls
            XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        }
    }

    func testCancellationAfterConfirmedHandoffAndWrongReceipt() async throws {
        let (request, protection) = try fixture()
        let owner = CopyWorkflowOwner(mode: .cancelAfterDelivery)
        let task = Task {
            await PrivateKeyInspectionAndEditing(identities: owner, clock: CopyWorkflowClock())
                .copy(request, protection: protection, interaction: .foreground)
        }
        guard case .delivered = await task.value else { return XCTFail("Confirmed handoff was lost") }
        let wrong = CopyWorkflowOwner(mode: .wrongReceipt)
        let result = await PrivateKeyInspectionAndEditing(identities: wrong, clock: CopyWorkflowClock())
            .copy(request, protection: protection, interaction: .foreground)
        guard case .reconciliationRequired(let failure) = result else { return XCTFail("Wrong receipt accepted") }
        XCTAssertEqual(failure.code, .unknownOutcome)
    }

    private func fixture(purpose: IdentityProtectedTransferPurpose = .protectedKeyCopy)
        throws -> (IdentityProtectedDestinationRequest, ExportProtection) {
        let scope = try Scope(installationID: InstallationID(rawValue: UUID()), accountID: AccountID(rawValue: UUID()),
                              teamID: AppleTeamID(rawValue: "ABCDE12345"))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), team: TeamGeneration(rawValue: 1))
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
        let identity = try IdentityReference(identityID: IdentityID(UUID()), scope: scope, generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 2), identityRevision: IdentityRevision(rawValue: 1))
        let recipient = UUID()
        let request = try IdentityProtectedDestinationRequest(identity: identity, operation: operation, purpose: purpose,
            destination: .shareBridge, recipientID: recipient, deadline: deadline)
        let password = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .exportPassphrase, operation: operation, scope: scope, generations: generations, deadline: deadline)
        return (request, ExportProtection(owner: .identities, purpose: purpose.protectionPurpose, recipientID: recipient,
            destination: .shareBridge, format: .pkcs12Identity, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: password))
    }
}

private struct CopyWorkflowClock: MonotonicClock {
    let value: UInt64
    init(now: UInt64 = 100) { value = now }
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: value) }
}

private actor CopyWorkflowOwner: IdentityProtectedExportPort {
    enum Mode: Sendable { case success, cancelAfterDelivery, wrongReceipt, failure(FailureCode) }
    let mode: Mode
    private(set) var calls: [String] = []
    init(mode: Mode) { self.mode = mode }

    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission {
        calls.append("admit")
        return IdentityProtectedDestinationAdmission(id: UUID(), request: request)
    }

    func authorizeProtectedTransfer(_ admission: IdentityProtectedDestinationAdmission, protection: ExportProtection,
        interaction: InteractionPolicy) async throws -> IdentityProtectedTransferRequest {
        calls.append("authorize")
        let binding = admission.request
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: binding.operation.operationID,
            attemptID: binding.operation.attemptID, generations: binding.identity.generations, deadline: binding.deadline,
            choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: decision.operationID,
            attemptID: decision.attemptID, generations: decision.generations, choice: .approve)
        return try IdentityProtectedTransferRequest(approval: IdentityProtectedTransferApproval(
            admission: admission, decisionRequest: decision, answer: answer), protection: protection)
    }

    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt {
        calls.append("transfer")
        if case .failure(let code) = mode {
            throw Failure(classification: FailureClassification(domain: .security, code: code, phase: .committing,
                retry: code == .unknownOutcome || code == .partialEffect ? .afterReconciliation : .never,
                effectCertainty: code == .unknownOutcome ? .unknown : (code == .partialEffect ? .partial : .unavailable),
                recoveryAction: .none))
        }
        if case .cancelAfterDelivery = mode { withUnsafeCurrentTask { $0?.cancel() } }
        if case .wrongReceipt = mode {
            let r = request.identity
            let other = try IdentityProtectedDestinationRequest(identity: r, operation: request.operation,
                purpose: .portableExport, destination: request.destinationAdmission.request.destination,
                recipientID: request.destinationAdmission.request.recipientID, deadline: request.destinationAdmission.request.deadline)
            let decision = request.approval.decisionRequest, answer = request.approval.answer
            let approval = try IdentityProtectedTransferApproval(admission: IdentityProtectedDestinationAdmission(id: UUID(), request: other),
                decisionRequest: decision, answer: answer)
            let p = request.protection
            let protection = ExportProtection(owner: p.owner, purpose: .identityExport, recipientID: p.recipientID,
                destination: p.destination, format: p.format, mode: p.mode, explicitConsent: p.explicitConsent,
                requiresPassphrase: p.requiresPassphrase, passphrase: p.passphrase)
            let otherRequest = try IdentityProtectedTransferRequest(approval: approval, protection: protection)
            return IdentityProtectedHandoffReceipt(id: UUID(), request: otherRequest, exportLeaseID: UUID(),
                completedAt: MonotonicInstant(uptimeNanoseconds: 100))
        }
        return IdentityProtectedHandoffReceipt(id: UUID(), request: request, exportLeaseID: UUID(),
            completedAt: MonotonicInstant(uptimeNanoseconds: 100))
    }
}
