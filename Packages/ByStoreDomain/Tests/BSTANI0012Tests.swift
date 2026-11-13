import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTANI0012Tests: XCTestCase {
    func testProviderScopeIsAccountOrAttemptScopedAndNeverContainsTeamIdentity() throws {
        let fixture = Fixture()
        let accountScope = fixture.providerScope(owner: .account(fixture.accountID))
        let otherAccountScope = fixture.providerScope(owner: .account(Fixture.accountID(20)))
        let attemptScope = fixture.providerScope(owner: .loginAttempt(fixture.attemptID))

        XCTAssertNotEqual(accountScope, otherAccountScope)
        XCTAssertNotEqual(accountScope, attemptScope)
        XCTAssertEqual(accountScope.providerID, fixture.providerID)
        XCTAssertEqual(accountScope.revision.configurationRevision.rawValue, 1)
        XCTAssertNil(Mirror(reflecting: accountScope).children.first { $0.label == "teamID" })
        XCTAssertEqual(try accountScope.protectedStorageScope().teamID, nil)

        XCTAssertThrowsError(try accountScope.validate(currentScope: otherAccountScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try attemptScope.validate(operation: fixture.operation(attempt: Fixture.attemptID(21)))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        requireSendable(ProviderScope.self)
        requireSendable(ProviderRevision.self)
    }

    func testAnisetteRequestRejectsWrongAttemptStaleScopeAndInclusiveExpiry() throws {
        let fixture = Fixture()
        let attemptScope = fixture.providerScope(owner: .loginAttempt(fixture.attemptID))
        let request = try fixture.request(scope: attemptScope)

        XCTAssertNoThrow(try request.validate(currentScope: attemptScope, at: fixture.now))
        XCTAssertThrowsError(try fixture.request(
            scope: attemptScope,
            operation: fixture.operation(attempt: Fixture.attemptID(22))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try request.validate(
            currentScope: fixture.providerScope(owner: .loginAttempt(fixture.attemptID), generation: 2),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try request.validate(currentScope: attemptScope, at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        requireSendable(AnisetteRequest.self)
        requireSendable(AnisettePort.self)
    }

    func testEndpointAndHeaderValuesRejectUnsafeInputAndRedactExchangeMaterial() throws {
        XCTAssertNoThrow(try ProviderEndpoint(url: URL(string: "https://provider.example/v1")!))
        XCTAssertNoThrow(try ProviderEndpoint(url: URL(string: "wss://provider.example/socket")!))
        for value in ["http://provider.example", "file:///tmp/provider", "https://user:pass@provider.example"] {
            XCTAssertThrowsError(try ProviderEndpoint(url: URL(string: value)!)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }

        let secretHeaderValue = "synthetic-anisette-exchange-secret"
        let headerValue = try ProviderHeaderValue(rawValue: secretHeaderValue)
        let overrides = try ProviderHeaderOverrides(entries: [
            .init(field: .customLocale, value: try ProviderHeaderValue(rawValue: "en_US")),
            .init(field: .customSerialNumber, value: headerValue)
        ])
        XCTAssertEqual(overrides.entries.map(\.field), [.customLocale, .customSerialNumber])
        XCTAssertEqual(overrides.value(for: .customSerialNumber), headerValue)
        XCTAssertFalse(String(describing: overrides).contains(secretHeaderValue))
        XCTAssertNoThrow(try ProviderHeaderOverrides(entries: [
            .init(field: .customDeviceID, value: try ProviderHeaderValue(rawValue: "00000000-0000-0000-0000-000000000001")),
            .init(field: .customLocalUserID, value: try ProviderHeaderValue(rawValue: String(repeating: "0", count: 63) + "1")),
            .init(field: .customRoutingInfo, value: try ProviderHeaderValue(rawValue: "17106176")),
            .init(field: .customTimeZone, value: try ProviderHeaderValue(rawValue: "America/Los_Angeles"))
        ]))

        let headers = try AnisetteHeaders(entries: [
            .init(key: .oneTimePassword, value: headerValue),
            .init(key: .locale, value: try ProviderHeaderValue(rawValue: "en_US"))
        ])
        XCTAssertEqual(headers.entries.map(\.key), [.oneTimePassword, .locale])
        XCTAssertEqual(headers.value(for: .oneTimePassword), headerValue)
        XCTAssertFalse(String(describing: headers).contains(secretHeaderValue))
        XCTAssertEqual(ProviderOverrideField.allCases.count, 9)
        XCTAssertEqual(AnisetteHeaderKey.allCases.count, 9)
        XCTAssertFalse(ProviderHeaderValue.self is any Encodable.Type)
        XCTAssertFalse(AnisetteHeaders.self is any Encodable.Type)

        XCTAssertFalse(String(reflecting: headerValue).contains(secretHeaderValue))

        for invalid in ["", "bad\r\nheader", "bad\u{0001}header"] {
            XCTAssertThrowsError(try ProviderHeaderValue(rawValue: invalid)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try ProviderHeaderValue(rawValue: String(repeating: "x", count: 4097))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try ProviderHeaderOverrides(entries: [
            .init(field: .customLocale, value: try ProviderHeaderValue(rawValue: "en_US")),
            .init(field: .customLocale, value: try ProviderHeaderValue(rawValue: "fr_FR"))
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        for (field, invalidValue) in [
            (ProviderOverrideField.customDeviceID, "not-a-uuid"),
            (ProviderOverrideField.customLocalUserID, "not-64-hex"),
            (ProviderOverrideField.customLocale, "zz_ZZ"),
            (ProviderOverrideField.customTimeZone, "No/Such_Zone"),
            (ProviderOverrideField.customRoutingInfo, "not-numeric")
        ] {
            XCTAssertThrowsError(try ProviderHeaderOverrides(entries: [
                .init(field: field, value: try ProviderHeaderValue(rawValue: invalidValue))
            ])) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try AnisetteHeaders(entries: [
            .init(key: .oneTimePassword, value: try ProviderHeaderValue(rawValue: "synthetic-one")),
            .init(key: .oneTimePassword, value: try ProviderHeaderValue(rawValue: "synthetic-two"))
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProviderConfigurationRequiresRecordedConsentAndCurrentUnexpiredScope() throws {
        let fixture = Fixture()
        let scope = fixture.providerScope(owner: .account(fixture.accountID))
        let endpoint = try ProviderEndpoint(url: URL(string: "https://provider.example/anisette")!)
        let headers = try ProviderHeaderOverrides()

        XCTAssertThrowsError(try ProviderConfiguration(
            scope: scope,
            mode: .remote,
            endpoint: endpoint,
            metadataPolicy: .authenticatedOnly,
            headerOverrides: headers,
            consent: .notGranted,
            deadline: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let configuration = try ProviderConfiguration(
            scope: scope,
            mode: .remote,
            endpoint: endpoint,
            metadataPolicy: .authenticatedOnly,
            headerOverrides: headers,
            consent: .approved(DecisionID(rawValue: Fixture.uuid(30))),
            deadline: fixture.deadline
        )
        XCTAssertNoThrow(try configuration.validate(currentScope: scope, at: fixture.now))
        XCTAssertThrowsError(try configuration.validate(
            currentScope: fixture.providerScope(owner: .account(fixture.accountID), generation: 2),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try configuration.validate(currentScope: scope, at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(String(describing: configuration).contains("provider.example"))
    }

    func testAnisetteLeaseBindsOperationPurposeScopeRevisionAndDeadline() throws {
        let fixture = Fixture()
        let scope = fixture.providerScope(owner: .loginAttempt(fixture.attemptID))
        let request = try fixture.request(scope: scope)
        let secret = try ProviderHeaderValue(rawValue: "synthetic-one-time-header")
        let headers = try AnisetteHeaders(entries: [
            .init(key: .oneTimePassword, value: secret)
        ])
        let lease = try AnisetteLease(request: request, headers: headers, acquiredAt: fixture.now)

        XCTAssertNoThrow(try lease.validate(request: request, currentScope: scope, at: fixture.now))
        XCTAssertThrowsError(try lease.validate(
            request: request,
            currentScope: fixture.providerScope(owner: .loginAttempt(fixture.attemptID), generation: 2),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try lease.validate(request: request, currentScope: scope, at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(String(describing: lease).contains("synthetic-one-time-header"))
        XCTAssertFalse(String(reflecting: lease).contains("synthetic-one-time-header"))
        XCTAssertNil(Mirror(reflecting: lease).children.first { $0.label == "adiBlob" })
    }

    func testProviderStateReferencesRequireAnisetteOwnerPurposeScopeAndGeneration() throws {
        let fixture = Fixture()
        let scope = fixture.providerScope(owner: .account(fixture.accountID))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 7))
        let reference = try fixture.secretReference(scope: scope, generations: generations)
        let snapshot = try fixture.snapshot(scope: scope, generations: generations, adiReference: reference)

        XCTAssertEqual(snapshot.usableADIReference, reference)
        XCTAssertNoThrow(try snapshot.validate(currentScope: scope))
        XCTAssertThrowsError(try snapshot.validate(
            currentScope: fixture.providerScope(owner: .account(fixture.accountID), revision: 2)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertFalse(String(describing: snapshot).contains(reference.id.uuidString))

        let wrongOwner = try fixture.secretReference(
            scope: scope,
            generations: generations,
            owner: .accounts
        )
        XCTAssertThrowsError(try fixture.snapshot(scope: scope, generations: generations, adiReference: wrongOwner)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongScope = try fixture.secretReference(
            scope: fixture.providerScope(owner: .account(Fixture.accountID(40))),
            generations: generations
        )
        XCTAssertThrowsError(try fixture.snapshot(scope: scope, generations: generations, adiReference: wrongScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongGeneration = try fixture.secretReference(
            scope: scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 8))
        )
        XCTAssertThrowsError(try fixture.snapshot(scope: scope, generations: generations, adiReference: wrongGeneration)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try fixture.snapshot(
            scope: scope,
            generations: generations,
            adiReference: nil,
            status: .ready
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let quarantined = try fixture.snapshot(
            scope: scope,
            generations: generations,
            adiReference: reference,
            status: .quarantined
        )
        XCTAssertNil(quarantined.usableADIReference)
    }

    func testTransferCandidateAndApprovedBatchCarryOnlyScopedReferencesAndCASRevision() throws {
        let fixture = Fixture()
        let sourceScope = fixture.providerScope(owner: .account(fixture.accountID))
        let destinationScope = fixture.providerScope(
            owner: .loginAttempt(fixture.attemptID),
            provider: "another-provider",
            revision: 4
        )
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 7))
        let source = try fixture.snapshot(
            scope: sourceScope,
            generations: generations,
            adiReference: fixture.secretReference(scope: sourceScope, generations: generations)
        )
        let candidate = try fixture.transferCandidate(source: source, destination: destinationScope)
        XCTAssertNoThrow(try candidate.validate(at: fixture.now))
        XCTAssertThrowsError(try candidate.validate(at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.transferCandidate(
            source: source,
            destination: destinationScope,
            operation: fixture.operation(attempt: Fixture.attemptID(55))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let batch = try OwnerApprovedProviderBatch(
            id: Fixture.uuid(60),
            approvalID: DecisionID(rawValue: Fixture.uuid(61)),
            candidate: candidate,
            destinationState: fixture.snapshot(
                scope: candidate.destinationScope,
                generations: generations,
                adiReference: fixture.secretReference(scope: candidate.destinationScope, generations: generations),
                revision: 7
            ),
            stagedAt: fixture.now
        )
        XCTAssertNoThrow(try batch.validate(candidate: candidate, at: fixture.now))
        XCTAssertEqual(batch.expectedDestinationRevision, candidate.expectedDestinationRevision)
        XCTAssertFalse(String(describing: batch).contains("synthetic"))
        XCTAssertNil(Mirror(reflecting: batch).children.first { $0.label == "rawADI" })

        let changedCandidate = try fixture.transferCandidate(
            source: source,
            destination: destinationScope,
            revision: 2
        )
        XCTAssertThrowsError(try batch.validate(candidate: changedCandidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        requireSendable(AnisetteTransferCandidate.self)
        requireSendable(OwnerApprovedProviderBatch.self)
    }

    func testUnknownTransferAndResetFailuresKeepLastGoodReferenceAvailable() async throws {
        let fixture = Fixture()
        let scope = fixture.providerScope(owner: .account(fixture.accountID))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 7))
        let lastGood = try fixture.secretReference(scope: scope, generations: generations)
        let snapshot = try fixture.snapshot(scope: scope, generations: generations, adiReference: lastGood)
        let candidate = try fixture.transferCandidate(
            source: snapshot,
            destination: fixture.providerScope(owner: .loginAttempt(fixture.attemptID), provider: "destination")
        )
        let failure = Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .persistenceFailure,
                phase: .committing,
                retry: .afterReconciliation,
                effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            )
        )
        let port = FailureInjectingAnisettePort(failure: failure)

        do {
            _ = try await port.stageTransfer(candidate)
            XCTFail("An uncertain transfer persistence failure must remain visible")
        } catch let received as Failure {
            XCTAssertEqual(received.code, .persistenceFailure)
            XCTAssertEqual(received.effectCertainty, .unknown)
            XCTAssertEqual(received.recoveryAction, .reconcileEffect)
        }
        do {
            try await port.reset(scope, retention: .retainLastGoodADIUntilReplacement)
            XCTFail("An uncertain reset failure must remain visible")
        } catch let received as Failure {
            XCTAssertEqual(received.code, .persistenceFailure)
            XCTAssertEqual(received.effectCertainty, .unknown)
            XCTAssertEqual(received.recoveryAction, .reconcileEffect)
        }

        XCTAssertEqual(snapshot.usableADIReference, lastGood)
        XCTAssertFalse(String(describing: snapshot).contains(lastGood.id.uuidString))
    }

    func testCancelledPortCallCompletesWithoutRecordingAnAcquisition() async throws {
        let fixture = Fixture()
        let request = try fixture.request(scope: fixture.providerScope(owner: .loginAttempt(fixture.attemptID)))
        let gate = CancellationGate()
        let port = RecordingAnisettePort(gate: gate)

        let task = Task { try await port.acquire(request) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("A cancelled provider request must not produce a lease")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        let acquisitionCount = await port.acquisitionCount
        XCTAssertEqual(acquisitionCount, 0)
    }
}

private struct Fixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = Self.accountID(2)
    let attemptID = Self.attemptID(3)
    let providerID = ProviderID(rawValue: "synthetic-provider")
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 500))

    func providerScope(
        owner: ProviderStateOwner,
        provider: String = "synthetic-provider",
        revision: UInt64 = 1,
        generation: UInt64 = 1
    ) -> ProviderScope {
        let providerID = ProviderID(rawValue: provider)
        return ProviderScope(
            installationID: installationID,
            owner: owner,
            revision: ProviderRevision(
                providerID: providerID,
                configurationRevision: ProviderConfigurationRevision(rawValue: revision),
                generation: ProviderGeneration(rawValue: generation)
            )
        )
    }

    func operation(attempt: AttemptID? = nil) -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(4)),
            attemptID: attempt ?? attemptID
        )
    }

    func request(scope: ProviderScope, operation: OperationIdentity? = nil) throws -> AnisetteRequest {
        try AnisetteRequest(
            operation: operation ?? self.operation(),
            scope: scope,
            purpose: AnisettePurpose(rawValue: "apple-authentication"),
            deadline: deadline
        )
    }

    func secretReference(
        scope: ProviderScope,
        generations: ContextGenerations,
        owner: ProtectedValueOwner = .anisette,
        purpose: ProtectedValuePurpose = .providerState
    ) throws -> SecretRef {
        SecretRef(
            id: Self.uuid(10),
            owner: owner,
            purpose: purpose,
            scope: try scope.protectedStorageScope(),
            generations: generations,
            protectionClass: .providerState
        )
    }

    func snapshot(
        scope: ProviderScope,
        generations: ContextGenerations,
        adiReference: SecretRef?,
            status: ADIProvisioningStatus = .ready,
            revision: UInt64 = 4
    ) throws -> ProviderStateSnapshot {
        try ProviderStateSnapshot(
            stateID: ProviderStateID(rawValue: Self.uuid(11)),
            scope: scope,
                revision: ProviderStateRevision(rawValue: revision),
            provisioningStatus: status,
            adiIdentifierReference: nil,
            adiBlobReference: adiReference,
            libraryManifestDigest: nil,
            protectedGenerations: generations
        )
    }

    func transferCandidate(
        source: ProviderStateSnapshot,
        destination: ProviderScope,
        operation: OperationIdentity? = nil,
        revision: UInt64 = 1
    ) throws -> AnisetteTransferCandidate {
        try AnisetteTransferCandidate(
            id: Self.uuid(12),
            revision: ProviderTransferCandidateRevision(rawValue: revision),
            operation: operation ?? self.operation(),
            source: source,
            destinationScope: destination,
            expectedDestinationRevision: ProviderStateRevision(rawValue: 6),
            deadline: deadline
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func accountID(_ value: UInt8) -> AccountID {
        AccountID(rawValue: uuid(value))
    }

    static func attemptID(_ value: UInt8) -> AttemptID {
        AttemptID(rawValue: uuid(value))
    }
}

private actor CancellationGate {
    private var hasEntered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func pause() async {
        hasEntered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor RecordingAnisettePort: AnisettePort {
    private let gate: CancellationGate
    private(set) var acquisitionCount = 0

    init(gate: CancellationGate) {
        self.gate = gate
    }

    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        await gate.pause()
        do {
            try Task.checkCancellation()
        } catch {
            throw Failure.normalized(
                error,
                as: FailureClassification(
                    domain: .cancellation,
                    code: .cancelled,
                    phase: .acquiring,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .startNewAttempt
                ),
                operationID: request.operation.operationID,
                attemptID: request.operation.attemptID
            )
        }
        acquisitionCount += 1
        return try AnisetteLease(
            request: request,
            headers: try AnisetteHeaders(),
            acquiredAt: MonotonicInstant(uptimeNanoseconds: 100)
        )
    }

    func configure(_ candidate: ProviderConfiguration) async throws -> ProviderRevision {
        candidate.scope.revision
    }

    func invalidate(_ scope: ProviderScope, reason: ProviderInvalidation) async {}

    func stageTransfer(_ candidate: AnisetteTransferCandidate) async throws -> OwnerApprovedProviderBatch {
        let fixture = Fixture()
        return try OwnerApprovedProviderBatch(
            id: Fixture.uuid(70),
            approvalID: DecisionID(rawValue: Fixture.uuid(71)),
            candidate: candidate,
            destinationState: try fixture.snapshot(
                scope: candidate.destinationScope,
                generations: candidate.source.protectedGenerations,
                adiReference: try fixture.secretReference(
                    scope: candidate.destinationScope,
                    generations: candidate.source.protectedGenerations
                ),
                revision: (candidate.expectedDestinationRevision?.rawValue ?? 0) + 1
            ),
            stagedAt: MonotonicInstant(uptimeNanoseconds: 100)
        )
    }

    func reset(_ scope: ProviderScope, retention: ADIRetention) async throws {}
}

private actor FailureInjectingAnisettePort: AnisettePort {
    private let failure: Failure

    init(failure: Failure) {
        self.failure = failure
    }

    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        throw failure
    }

    func configure(_ candidate: ProviderConfiguration) async throws -> ProviderRevision {
        throw failure
    }

    func invalidate(_ scope: ProviderScope, reason: ProviderInvalidation) async {}

    func stageTransfer(_ candidate: AnisetteTransferCandidate) async throws -> OwnerApprovedProviderBatch {
        throw failure
    }

    func reset(_ scope: ProviderScope, retention: ADIRetention) async throws {
        throw failure
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}
