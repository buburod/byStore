import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

/// Exercises the portable workflow with a deterministic owner. The infrastructure suite
/// separately exercises the real codec, protected store, consent and lease boundaries.
final class BSTIDN0011Tests: XCTestCase {
    func testConfirmedExportPreservesExactBinding() async throws {
        let (request, protection) = try fixture()
        let owner = ExportWorkflowOwner(mode: .success)
        let result = await P12IdentityExport(identities: owner, clock: ExportWorkflowClock()).run(
            request, protection: protection, interaction: .foreground)
        guard case .delivered(let receipt) = result else { return XCTFail("Expected confirmed handoff") }
        XCTAssertEqual(receipt.identity, request.identity)
        XCTAssertEqual(receipt.operation, request.operation)
        XCTAssertEqual(receipt.recipientID, request.recipientID)
        let calls = await owner.calls
        XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        XCTAssertFalse(String(reflecting: result).contains(request.recipientID.uuidString))
    }

    func testRefusalAndUncertainOutcomesNeverRetry() async throws {
        for code in [FailureCode.userRejected, .staleGeneration, .deadlineExceeded, .cancelled,
                     .persistenceFailure, .partialEffect, .unknownOutcome] {
            let (request, protection) = try fixture()
            let owner = ExportWorkflowOwner(mode: .failure(code))
            let result = await P12IdentityExport(identities: owner, clock: ExportWorkflowClock()).run(
                request, protection: protection, interaction: .foreground)
            switch result {
            case .rejected(let failure):
                XCTAssertFalse(code == .partialEffect || code == .unknownOutcome)
                XCTAssertEqual(failure.code, code)
            case .reconciliationRequired(let failure):
                XCTAssertTrue(code == .partialEffect || code == .unknownOutcome)
                XCTAssertEqual(failure.code, code)
            case .delivered: XCTFail("A failed transfer cannot be confirmed")
            }
            let calls = await owner.calls
            XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        }
    }

    func testInvalidProtectionAndKeyCopyNeverReachOwner() async throws {
        let (request, protection) = try fixture()
        let (copy, _) = try fixture(purpose: .protectedKeyCopy)
        let bad = ExportProtection(owner: .identities, purpose: .identityExport, recipientID: request.recipientID,
            destination: .shareBridge, format: .pkcs12Identity, mode: .sanitized, explicitConsent: true,
            requiresPassphrase: true, passphrase: protection.passphrase)
        for (candidate, policy) in [(request, bad), (copy, protection)] {
            let owner = ExportWorkflowOwner(mode: .success)
            guard case .rejected(let failure) = await P12IdentityExport(identities: owner,
                clock: ExportWorkflowClock()).run(candidate, protection: policy, interaction: .foreground) else {
                return XCTFail("Unsupported exports must fail before admission")
            }
            XCTAssertEqual(failure.code, .invalidInput)
            let calls = await owner.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testCancellationAndExpiryBeforeAdmission() async throws {
        let (request, protection) = try fixture()
        let owner = ExportWorkflowOwner(mode: .success)
        let expired = await P12IdentityExport(identities: owner, clock: ExportWorkflowClock(now: 1_000)).run(
            request, protection: protection, interaction: .foreground)
        guard case .rejected(let expiry) = expired else { return XCTFail("Expected expiry") }
        XCTAssertEqual(expiry.code, .deadlineExceeded)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await P12IdentityExport(identities: owner, clock: ExportWorkflowClock()).run(
                request, protection: protection, interaction: .foreground)
        }
        guard case .rejected(let cancelled) = await task.value else { return XCTFail("Expected cancellation") }
        XCTAssertEqual(cancelled.code, .cancelled)
        let calls = await owner.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testMismatchedAdmissionAndConfirmedCancellation() async throws {
        let (request, protection) = try fixture()
        let wrong = ExportWorkflowOwner(mode: .wrongAdmission)
        guard case .rejected(let failure) = await P12IdentityExport(identities: wrong, clock: ExportWorkflowClock()).run(
            request, protection: protection, interaction: .foreground) else { return XCTFail("Expected stale admission") }
        XCTAssertEqual(failure.code, .staleGeneration)
        let wrongCalls = await wrong.calls
        XCTAssertEqual(wrongCalls, ["admit"])

        let confirmed = ExportWorkflowOwner(mode: .cancelAfterDelivery)
        let task = Task { await P12IdentityExport(identities: confirmed, clock: ExportWorkflowClock()).run(
            request, protection: protection, interaction: .foreground) }
        guard case .delivered = await task.value else { return XCTFail("Cancellation cannot erase a confirmed handoff") }
    }

    private func fixture(purpose: IdentityProtectedTransferPurpose = .portableExport)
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
        return (request, ExportProtection(owner: .identities, purpose: .identityExport, recipientID: recipient,
            destination: .shareBridge, format: .pkcs12Identity, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: password))
    }
}

private struct ExportWorkflowClock: MonotonicClock {
    var nowValue: UInt64 = 100
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: nowValue) }
    init(now: UInt64 = 100) { nowValue = now }
}

private actor ExportWorkflowOwner: IdentityProtectedExportPort {
    enum Mode: Sendable { case success, wrongAdmission, cancelAfterDelivery, failure(FailureCode) }
    let mode: Mode
    private(set) var calls: [String] = []
    init(mode: Mode) { self.mode = mode }

    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission {
        calls.append("admit")
        if case .wrongAdmission = mode {
            let other = try IdentityProtectedDestinationRequest(identity: request.identity, operation: request.operation,
                purpose: request.purpose, destination: request.destination, recipientID: UUID(), deadline: request.deadline)
            return IdentityProtectedDestinationAdmission(id: UUID(), request: other)
        }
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
        return IdentityProtectedHandoffReceipt(id: UUID(), request: request, exportLeaseID: UUID(),
            completedAt: MonotonicInstant(uptimeNanoseconds: 100))
    }
}
