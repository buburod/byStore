import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTDEV0010Tests: XCTestCase {
    func testExactLeaseClaimAndCorrelationForBothPairingProtocols() async throws {
        for kind in PairingProtocol.allCases {
            let fixture = try PairingCallbackFixture(protocolKind: kind)
            let owner = PairingCallbackOwner(fixture)
            let workflow = callback(owner, fixture)
            let result = await workflow.run(fixture.request)
            guard case .confirmed(let correlation) = result else { return XCTFail("Expected protected handoff") }
            XCTAssertEqual(correlation.nonce, fixture.request.nonce)
            XCTAssertTrue(correlation.matches(fixture.request.nonce, for: fixture.request))
            XCTAssertFalse(correlation.matches(RequestID(pairingCallbackID(21)), for: fixture.request))
            let changedRecord = try PairingCallbackFixture(protocolKind: kind, revision: 3)
            XCTAssertFalse(correlation.matches(fixture.request.nonce, for: changedRecord.request))
            let changedGeneration = try PairingCallbackFixture(protocolKind: kind, pairingGeneration: 9)
            XCTAssertFalse(correlation.matches(fixture.request.nonce, for: changedGeneration.request))
            let calls = await owner.calls
            XCTAssertEqual(calls, ["prepare", "handoff"])
            let replay = await workflow.run(fixture.request)
            assertRefused(replay, .staleGeneration)
            let afterReplay = await owner.calls
            XCTAssertEqual(afterReplay, ["prepare", "handoff", "prepare"])
            XCTAssertFalse(String(reflecting: result).contains(fixture.request.nonce.rawValue.uuidString))
            XCTAssertFalse(String(reflecting: correlation).contains("private-pairing-peer"))
        }
    }

    func testUntrustedNonceIncompatibleDeviceAndUnprotectedTransferNeverReachPreparation() async throws {
        let fixture = try PairingCallbackFixture()
        let owner = PairingCallbackOwner(fixture)
        let workflow = callback(owner, fixture)
        let request = fixture.request
        let wrongDevice = try Scope(installationID: request.context.scope.installationID,
                                    deviceID: DeviceID(pairingCallbackID(22)))
        let context = DeviceRequestContext(operation: request.context.operation, scope: wrongDevice,
            generations: request.context.generations, deadline: request.context.deadline)
        let unprotected = ExportProtection(owner: .pairing, purpose: .pairingExport, recipientID: request.protection.recipientID,
            destination: .shareBridge, format: .pairingRecord, mode: .sanitized, explicitConsent: true,
            requiresPassphrase: true, passphrase: request.protection.passphrase)
        let accountBound = try PairingCallbackFixture(accountID: AccountID(pairingCallbackID(27)))
        for (candidate, code) in [
            (PairingExportCallbackRequest(record: request.record, context: request.context, protection: request.protection,
                                          nonce: RequestID(pairingCallbackID(23))), FailureCode.invalidInput),
            (PairingExportCallbackRequest(record: request.record, context: context, protection: request.protection,
                                          nonce: request.nonce), .staleGeneration),
            (PairingExportCallbackRequest(record: request.record, context: request.context, protection: unprotected,
                                          nonce: request.nonce), .invalidInput),
            (accountBound.request, .invalidInput)
        ] {
            let result = await workflow.run(candidate)
            assertRefused(result, code)
        }
        let calls = await owner.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testOwnerAttestationAndExactConsentGateHandoff() async throws {
        let fixture = try PairingCallbackFixture()
        for (mode, code, expectedCalls) in [
            (PairingCallbackOwner.Mode.unverifiedRecipient, FailureCode.userRejected, ["prepare"]),
            (.rejectedConsent, .userRejected, ["prepare", "revoke"]),
            (.staleConsent, .staleGeneration, ["prepare", "revoke"])
        ] {
            let owner = PairingCallbackOwner(fixture, mode: mode)
            let result = await callback(owner, fixture).run(fixture.request)
            assertRefused(result, code)
            let calls = await owner.calls
            XCTAssertEqual(calls, expectedCalls)
        }
    }

    func testForeignLeaseOrRecordRetainsAttemptForReadbackWithoutTouchingOtherOutput() async throws {
        let fixture = try PairingCallbackFixture()
        for mode in [PairingCallbackOwner.Mode.foreignLease, .differentRecord] {
            let owner = PairingCallbackOwner(fixture, mode: mode)
            let result = await callback(owner, fixture).run(fixture.request)
            guard case .reconciliationRequired(let correlation, let primary, nil) = result else {
                return XCTFail("Expected reconciliation of the original attempt")
            }
            XCTAssertTrue(correlation.matches(fixture.request.nonce, for: fixture.request))
            XCTAssertEqual(primary.code, .unknownOutcome)
            let calls = await owner.calls
            XCTAssertEqual(calls, ["prepare"])
        }
    }

    func testCancellationAfterPreparationRevokesUnusedLeaseAndPreservesPrimaryError() async throws {
        let fixture = try PairingCallbackFixture()
        for cleanupFails in [false, true] {
            let owner = PairingCallbackOwner(fixture, mode: .cancelAfterPreparation(cleanupFails: cleanupFails))
            let workflow = callback(owner, fixture)
            let result = await Task { await workflow.run(fixture.request) }.value
            if cleanupFails {
                guard case .reconciliationRequired(let correlation, let primary, let cleanup?) = result else {
                    return XCTFail("Expected retained cleanup evidence")
                }
                XCTAssertTrue(correlation.matches(fixture.request.nonce, for: fixture.request))
                XCTAssertEqual(primary.code, .cancelled)
                XCTAssertEqual(cleanup.code, .persistenceFailure)
            } else {
                assertRefused(result, .cancelled)
            }
            let calls = await owner.calls
            XCTAssertEqual(calls, ["prepare", "revoke"])
        }
    }

    func testOwnerDeadlineAndProtectedWriteFailureCannotDispatch() async throws {
        let fixture = try PairingCallbackFixture()
        let failing = PairingCallbackOwner(fixture, mode: .writeFailure)
        let failed = await callback(failing, fixture).run(fixture.request)
        assertRefused(failed, .persistenceFailure)
        let failedCalls = await failing.calls
        XCTAssertEqual(failedCalls, ["prepare"])
        let expired = PairingCallbackOwner(fixture, mode: .expireAfterPreparation)
        let timedOut = await callback(expired, fixture).run(fixture.request)
        assertRefused(timedOut, .deadlineExceeded)
        let expiredCalls = await expired.calls
        XCTAssertEqual(expiredCalls, ["prepare", "revoke"])
    }

    func testUncertainDeliveryAndLateCancellationPreserveAuthoritativeResult() async throws {
        let fixture = try PairingCallbackFixture()
        for (mode, code) in [
            (PairingCallbackOwner.Mode.unknownDelivery, FailureCode.unknownOutcome),
            (.partialDelivery, .partialEffect),
            (.mismatchedReceipt, .unknownOutcome)
        ] {
            let owner = PairingCallbackOwner(fixture, mode: mode)
            let workflow = callback(owner, fixture)
            let result = await workflow.run(fixture.request)
            guard case .reconciliationRequired(let correlation, let primary, nil) = result else {
                return XCTFail("Expected an uncertain dispatch")
            }
            XCTAssertTrue(correlation.matches(fixture.request.nonce, for: fixture.request))
            XCTAssertEqual(primary.code, code)
            XCTAssertEqual(primary.operationID, fixture.request.context.operation.operationID)
            XCTAssertEqual(primary.attemptID, fixture.request.context.operation.attemptID)
            XCTAssertEqual(primary.scope, fixture.request.context.scope)
            assertRefused(await workflow.run(fixture.request), .staleGeneration)
            let calls = await owner.calls
            XCTAssertEqual(calls, ["prepare", "handoff", "prepare"])
        }
        let confirmedOwner = PairingCallbackOwner(fixture, mode: .confirmedAfterCancellation)
        let workflow = callback(confirmedOwner, fixture)
        let result = await Task { await workflow.run(fixture.request) }.value
        guard case .confirmed = result else { return XCTFail("Expected confirmed handoff despite late cancellation") }
        let calls = await confirmedOwner.calls
        XCTAssertEqual(calls, ["prepare", "handoff"])
    }

    private func callback(_ owner: PairingCallbackOwner, _ fixture: PairingCallbackFixture) -> PairingExportCallback {
        PairingExportCallback(prepare: { try await owner.prepare($0) }, handoff: { try await owner.handoff($0) },
                              revokeUnused: { try await owner.revoke($0) }, clock: fixture.clock)
    }

    private func assertRefused(_ result: PairingExportCallbackOutcome, _ expected: FailureCode,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .refused(let failure) = result else { return XCTFail("Expected refusal", file: file, line: line) }
        XCTAssertEqual(failure.code, expected, file: file, line: line)
    }
}

private func pairingCallbackID(_ byte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
}

private final class PairingCallbackClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { ticks = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
}

private struct PairingCallbackFixture: Sendable {
    let clock = PairingCallbackClock()
    let request: PairingExportCallbackRequest

    init(protocolKind: PairingProtocol = .lockdown, revision: UInt64 = 2, pairingGeneration: UInt64 = 8,
         accountID: AccountID? = nil) throws {
        let device = DeviceID(pairingCallbackID(2))
        let scope = try Scope(installationID: InstallationID(pairingCallbackID(3)), accountID: accountID, deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 4), pairing: .init(rawValue: pairingGeneration))
        let nonce = RequestID(pairingCallbackID(4))
        let operation = OperationIdentity(operationID: .init(pairingCallbackID(5)),
                                          attemptID: .init(pairingCallbackID(6)), requestID: nonce)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: deadline)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: protocolKind,
            liveIdentifier: DevicePeerIdentifier("private-pairing-peer"), publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
        let credential = SecretRef(id: pairingCallbackID(7), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: generations, protectionClass: .pairingCredential)
        let identity = PairingRecordIdentity(recordID: PairingRecordID(pairingCallbackID(8)),
                                             contentDigest: PairingRecordContentDigest(digest: digest))
        let record = try PairingRecordRef(identity: identity, peer: peer, revision: revision, formatVersion: 1,
            credential: credential, scope: scope, generations: generations, status: .authenticated)
        let passphrase = SecretInput(id: pairingCallbackID(9), issuer: .appPresentation, intendedConsumer: .pairing,
            purpose: .exportPassphrase, operation: operation, scope: scope, generations: generations, deadline: deadline)
        let protection = ExportProtection(owner: .pairing, purpose: .pairingExport, recipientID: pairingCallbackID(10),
            destination: .shareBridge, format: .pairingRecord, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: passphrase)
        request = PairingExportCallbackRequest(record: record, context: context, protection: protection, nonce: nonce)
    }
}

private actor PairingCallbackOwner {
    enum Mode: Sendable {
        case confirmed, unverifiedRecipient, rejectedConsent, staleConsent, foreignLease, differentRecord
        case cancelAfterPreparation(cleanupFails: Bool), expireAfterPreparation, writeFailure
        case unknownDelivery, partialDelivery, mismatchedReceipt, confirmedAfterCancellation
    }

    let fixture: PairingCallbackFixture
    let mode: Mode
    private let claims: ProtectedFileExportLeaseRegistry
    private(set) var calls: [String] = []
    private var reserved: PairingExportCallbackPreparation?

    init(_ fixture: PairingCallbackFixture, mode: Mode = .confirmed) {
        self.fixture = fixture
        self.mode = mode
        claims = ProtectedFileExportLeaseRegistry(clock: fixture.clock)
    }

    func prepare(_ request: PairingExportCallbackRequest) throws -> PairingExportCallbackPreparation {
        calls.append("prepare")
        guard reserved == nil, request == fixture.request else { throw failure(.staleGeneration) }
        if case .unverifiedRecipient = mode { throw failure(.userRejected) }
        if case .writeFailure = mode { throw failure(.persistenceFailure) }
        let context = request.context
        var record = request
        if case .differentRecord = mode {
            let changed = try PairingCallbackFixture(protocolKind: request.record.peer.protocolKind, revision: 3)
            record = changed.request
        }
        let decision = try DecisionRequest(id: .init(pairingCallbackID(11)), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations, deadline: context.deadline,
            choices: [.approve, .reject])
        var attempt = decision.attemptID
        var choice = DecisionChoice.approve
        var handoff = request.nonce.rawValue
        if case .staleConsent = mode { attempt = .init(pairingCallbackID(24)) }
        if case .rejectedConsent = mode { choice = .reject }
        if case .foreignLease = mode { handoff = pairingCallbackID(25) }
        let answer = DecisionAnswer(requestID: decision.id, operationID: decision.operationID, attemptID: attempt,
                                    generations: decision.generations, choice: choice)
        let lease = try ExportLease(id: pairingCallbackID(12), stagedOutputID: pairingCallbackID(13), rootID: pairingCallbackID(14),
            handoffID: handoff, owner: .pairing, protection: request.protection, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: context.deadline, issuedAt: fixture.clock.now())
        let prepared = PairingExportCallbackPreparation(request: record, decision: decision, answer: answer, lease: lease)
        reserved = prepared
        if case .cancelAfterPreparation = mode { withUnsafeCurrentTask { $0?.cancel() } }
        if case .expireAfterPreparation = mode { fixture.clock.set(context.deadline.instant.uptimeNanoseconds) }
        return prepared
    }

    func handoff(_ prepared: PairingExportCallbackPreparation) throws -> PairingExportCallbackReceipt {
        calls.append("handoff")
        guard reserved?.lease == prepared.lease, prepared.request == fixture.request,
              prepared.answer.choice == .approve else { throw failure(.staleGeneration) }
        let context = prepared.request.context
        let authorization = try VaultScope(owner: .pairing, operation: context.operation, scope: context.scope,
            generations: context.generations, allowedActions: [.export], allowedPurposes: [.pairingExport],
            deadline: context.deadline)
        try claims.claim(prepared.lease, authorization: authorization, at: fixture.clock.now())
        var leaseID = prepared.lease.id
        switch mode {
        case .unknownDelivery: throw failure(.unknownOutcome, certainty: .unknown)
        case .partialDelivery: throw failure(.partialEffect, certainty: .partial)
        case .mismatchedReceipt: leaseID = pairingCallbackID(26)
        case .confirmedAfterCancellation: withUnsafeCurrentTask { $0?.cancel() }
        default: break
        }
        return PairingExportCallbackReceipt(id: pairingCallbackID(15), request: prepared.request,
                                             consentID: prepared.decision.id, leaseID: leaseID)
    }

    func revoke(_ prepared: PairingExportCallbackPreparation) throws {
        calls.append("revoke")
        guard !Task.isCancelled, reserved?.lease == prepared.lease else { throw failure(.staleGeneration) }
        if case .cancelAfterPreparation(cleanupFails: true) = mode { throw failure(.persistenceFailure) }
        reserved = nil
    }

    private func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let context = fixture.request.context
        let requiresReadback = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: .device, code: code, phase: .committing,
            retry: requiresReadback ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: requiresReadback ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
