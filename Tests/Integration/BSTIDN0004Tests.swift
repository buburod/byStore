import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTIDN0004Tests: XCTestCase {
    func testConfirmedCallbackCorrelatesOnlyTheExactOwnerAuthorizedAttempt() async throws {
        let fixture = try CallbackFixture()
        let owner = CallbackOwner(fixture)
        let result = await run(fixture, owner: owner)
        guard case .confirmed(let correlation) = result else { return XCTFail("Expected an authoritative result") }
        XCTAssertEqual(correlation.nonce, fixture.nonce)
        XCTAssertTrue(correlation.matches(fixture.nonce, for: fixture.request))
        XCTAssertFalse(correlation.matches(RequestID(callbackID(90)), for: fixture.request))
        let superseded = try CallbackFixture(identityRevision: 3, teamGeneration: 7)
        XCTAssertFalse(correlation.matches(fixture.nonce, for: superseded.request))
        let otherRecipient = try CallbackFixture(recipientID: callbackID(91))
        XCTAssertFalse(correlation.matches(fixture.nonce, for: otherRecipient.request))
        let newerAttempt = try CallbackFixture(attemptID: callbackID(92))
        XCTAssertFalse(correlation.matches(fixture.nonce, for: newerAttempt.request))
        let calls = await owner.calls
        XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        for diagnostic in [String(describing: result), String(reflecting: correlation)] {
            XCTAssertFalse(diagnostic.contains(fixture.nonce.rawValue.uuidString))
            XCTAssertFalse(diagnostic.contains(fixture.request.recipientID.uuidString))
            XCTAssertFalse(diagnostic.contains("private-callback-team"))
        }
    }

    func testInvalidNonceAndUnprotectedPolicyFailBeforeOwnerAdmission() async throws {
        let fixture = try CallbackFixture()
        let owner = CallbackOwner(fixture)
        for nonce in [RequestID(callbackID(91)), RequestID(callbackID(0))] {
            let result = await run(fixture, owner: owner, nonce: nonce)
            assertRefused(result, .invalidInput)
        }
        let protection = ExportProtection(owner: .identities, purpose: .identityExport, recipientID: fixture.request.recipientID,
            destination: .shareBridge, format: .pkcs12Identity, mode: .sanitized, explicitConsent: true,
            requiresPassphrase: true, passphrase: fixture.protection.passphrase)
        let result = await run(fixture, owner: owner, protection: protection)
        assertRefused(result, .invalidInput)
        let calls = await owner.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testRejectedRecipientOrConsentCannotReachHandoff() async throws {
        let fixture = try CallbackFixture()
        for (mode, expectedCalls) in [(CallbackOwner.Mode.refusedRecipient, ["admit"]), (.refusedConsent, ["admit", "authorize"])] {
            let owner = CallbackOwner(fixture, mode: mode)
            let result = await run(fixture, owner: owner)
            assertRefused(result, .userRejected)
            let calls = await owner.calls
            XCTAssertEqual(calls, expectedCalls)
        }
    }

    func testInvalidPasswordAndDefiniteStorageFailureCannotProduceSuccess() async throws {
        let fixture = try CallbackFixture()
        for code in [FailureCode.invalidInput, .persistenceFailure] {
            let owner = CallbackOwner(fixture, mode: .failure(code, .unavailable))
            let result = await run(fixture, owner: owner)
            assertRefused(result, code)
            let calls = await owner.calls
            XCTAssertEqual(calls, ["admit", "authorize", "transfer"])
        }
    }

    func testPartialUnknownAndUnattributedReceiptsRetainOriginalCorrelationWithoutRedispatch() async throws {
        let fixture = try CallbackFixture()
        let modes: [(CallbackOwner.Mode, FailureCode)] = [
            (.failure(.partialEffect, .partial), .partialEffect),
            (.failure(.unknownOutcome, .unknown), .unknownOutcome),
            (.transportError, .unknownOutcome),
            (.differentReceipt, .unknownOutcome),
            (.differentFailure, .unknownOutcome),
            (.emptyLease, .unknownOutcome)
        ]
        for (mode, expected) in modes {
            let owner = CallbackOwner(fixture, mode: mode)
            let result = await run(fixture, owner: owner)
            guard case .reconciliationRequired(let correlation, let failure) = result else {
                return XCTFail("Expected an uncertain result")
            }
            XCTAssertEqual(failure.code, expected)
            XCTAssertTrue(correlation.matches(fixture.nonce, for: fixture.request))
            XCTAssertTrue(failure.effectCertainty == .unknown || failure.effectCertainty == .partial)
            XCTAssertEqual(failure.operationID, fixture.request.operation.operationID)
            XCTAssertEqual(failure.attemptID, fixture.request.operation.attemptID)
            XCTAssertEqual(failure.scope, fixture.request.identity.scope)
            let replay = await run(fixture, owner: owner)
            assertRefused(replay, .staleGeneration)
            let calls = await owner.calls
            XCTAssertEqual(calls, ["admit", "authorize", "transfer", "admit"])
        }
    }

    func testCancellationAndExpiryPreserveTheDispatchBoundary() async throws {
        let fixture = try CallbackFixture()
        let owner = CallbackOwner(fixture)
        let clock = CallbackClock(uptimeNanoseconds: 25)
        let expired = await CertificateExportCallback(identities: owner, clock: clock).run(
            fixture.request, nonce: fixture.nonce, protection: fixture.protection, interaction: .foreground)
        assertRefused(expired, .deadlineExceeded)
        let workflow = CertificateExportCallback(identities: owner, clock: CallbackClock())
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await workflow.run(fixture.request, nonce: fixture.nonce, protection: fixture.protection, interaction: .foreground)
        }.value
        assertRefused(cancelled, .cancelled)
        let beforeCalls = await owner.calls
        XCTAssertTrue(beforeCalls.isEmpty)

        let confirmedOwner = CallbackOwner(fixture, mode: .confirmedAfterCancellation)
        let afterWorkflow = CertificateExportCallback(identities: confirmedOwner, clock: CallbackClock())
        let confirmed = await Task {
            await afterWorkflow.run(fixture.request, nonce: fixture.nonce, protection: fixture.protection, interaction: .foreground)
        }.value
        guard case .confirmed = confirmed else { return XCTFail("A confirmed handoff survives later cancellation") }
        let afterCalls = await confirmedOwner.calls
        XCTAssertEqual(afterCalls, ["admit", "authorize", "transfer"])
    }

    private func run(
        _ fixture: CallbackFixture, owner: CallbackOwner, nonce: RequestID? = nil, protection: ExportProtection? = nil
    ) async -> CertificateExportCallbackOutcome {
        await CertificateExportCallback(identities: owner, clock: CallbackClock()).run(
            fixture.request, nonce: nonce ?? fixture.nonce, protection: protection ?? fixture.protection, interaction: .foreground)
    }

    private func assertRefused(_ result: CertificateExportCallbackOutcome, _ expected: FailureCode,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .refused(let failure) = result else { return XCTFail("Expected refusal", file: file, line: line) }
        XCTAssertEqual(failure.code, expected, file: file, line: line)
    }
}

private struct CallbackClock: MonotonicClock {
    var uptimeNanoseconds: UInt64 = 10

    func now() -> MonotonicInstant { .init(uptimeNanoseconds: uptimeNanoseconds) }
}

private func callbackID(_ byte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
}

private struct CallbackFixture: Sendable {
    let nonce = RequestID(callbackID(1))
    let request: IdentityProtectedDestinationRequest
    let protection: ExportProtection

    init(identityRevision: UInt64 = 2, teamGeneration: UInt64 = 6, recipientID: UUID = callbackID(6),
         attemptID: UUID = callbackID(7)) throws {
        let scope = try Scope(installationID: InstallationID(callbackID(2)), accountID: AccountID(callbackID(3)),
                              teamID: AppleTeamID("private-callback-team"))
        let generations = ContextGenerations(account: .init(rawValue: 5), team: .init(rawValue: teamGeneration))
        let identity = try IdentityReference(identityID: IdentityID(callbackID(4)), scope: scope, generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 9), identityRevision: IdentityRevision(rawValue: identityRevision))
        let operation = OperationIdentity(operationID: .init(callbackID(5)), attemptID: .init(attemptID), requestID: nonce)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
        request = try IdentityProtectedDestinationRequest(identity: identity, operation: operation, purpose: .portableExport,
            destination: .shareBridge, recipientID: recipientID, deadline: deadline)
        let password = SecretInput(id: callbackID(8), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .exportPassphrase, operation: operation, scope: scope, generations: generations, deadline: deadline)
        protection = ExportProtection(owner: .identities, purpose: .identityExport, recipientID: recipientID,
            destination: .shareBridge, format: .pkcs12Identity, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: password)
    }
}

private actor CallbackOwner: IdentityProtectedExportPort {
    enum Mode: Sendable {
        case success, refusedRecipient, refusedConsent, transportError, differentReceipt, differentFailure, emptyLease
        case confirmedAfterCancellation
        case failure(FailureCode, EffectCertainty)
    }

    let fixture: CallbackFixture
    let mode: Mode
    private(set) var calls: [String] = []
    private var submitted = false

    init(_ fixture: CallbackFixture, mode: Mode = .success) {
        self.fixture = fixture
        self.mode = mode
    }

    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission {
        calls.append("admit")
        guard request == fixture.request, !submitted else { throw failure(.staleGeneration) }
        if case .refusedRecipient = mode { throw failure(.userRejected) }
        return IdentityProtectedDestinationAdmission(id: callbackID(9), request: request)
    }

    func authorizeProtectedTransfer(
        _ admission: IdentityProtectedDestinationAdmission, protection: ExportProtection, interaction: InteractionPolicy
    ) async throws -> IdentityProtectedTransferRequest {
        calls.append("authorize")
        guard interaction == .foreground, protection == fixture.protection else { throw failure(.userRejected) }
        if case .refusedConsent = mode { throw failure(.userRejected) }
        return try approved(admission, protection: protection)
    }

    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt {
        calls.append("transfer")
        guard !submitted else { throw failure(.staleGeneration) }
        submitted = true
        switch mode {
        case .failure(let code, let certainty): throw failure(code, certainty: certainty)
        case .transportError: throw URLError(.networkConnectionLost)
        case .differentFailure:
            throw Failure(classification: .init(domain: .security, code: .userRejected, phase: .committing,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: OperationID(callbackID(75)), scope: request.identity.scope)
        case .differentReceipt:
            let other = try CallbackFixture(recipientID: callbackID(60))
            let admission = IdentityProtectedDestinationAdmission(id: callbackID(61), request: other.request)
            return try receipt(for: approved(admission, protection: other.protection), lease: callbackID(62))
        case .emptyLease: return receipt(for: request, lease: callbackID(0))
        case .confirmedAfterCancellation:
            withUnsafeCurrentTask { $0?.cancel() }
            return receipt(for: request, lease: callbackID(10))
        default: return receipt(for: request, lease: callbackID(10))
        }
    }

    private func approved(
        _ admission: IdentityProtectedDestinationAdmission, protection: ExportProtection
    ) throws -> IdentityProtectedTransferRequest {
        let request = admission.request
        let decision = try DecisionRequest(id: .init(callbackID(11)), operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, generations: request.identity.generations, deadline: request.deadline,
            choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: decision.operationID,
            attemptID: decision.attemptID, generations: decision.generations, choice: .approve)
        return try IdentityProtectedTransferRequest(
            approval: IdentityProtectedTransferApproval(admission: admission, decisionRequest: decision, answer: answer),
            protection: protection)
    }

    private func receipt(for request: IdentityProtectedTransferRequest, lease: UUID) -> IdentityProtectedHandoffReceipt {
        IdentityProtectedHandoffReceipt(id: callbackID(12), request: request, exportLeaseID: lease, completedAt: CallbackClock().now())
    }

    private func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let requiresReadback = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: .security, code: code, phase: .committing,
            retry: requiresReadback ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: requiresReadback ? .reconcileEffect : .none),
            operationID: fixture.request.operation.operationID, attemptID: fixture.request.operation.attemptID,
            scope: fixture.request.identity.scope)
    }
}
