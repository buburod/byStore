@_spi(AccountTransfer) import ByStoreDomain
@testable import ByStoreInfrastructure
@_spi(AccountTransfer) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTACC0011Tests: XCTestCase {
    func testMissingAndUnpublishedFilesNeverStartImportDuringDiscovery() async throws {
        let f = try BootstrapFixture()
        let port = BootstrapTransfer(f.status(.pending))
        let bootstrap = f.workflow(port)
        let legacy = try M03AccountImportState(fileFingerprint: .init(f.file.digest.hex))
        XCTAssertEqual(legacy.fileFingerprint?.value, f.file.digest.hex)
        let missing = try await bootstrap.discover(nil)
        let offered = try await bootstrap.discover(f.file)
        XCTAssertEqual(missing, .missing)
        XCTAssertEqual(offered, .review(f.file))
        let staged = await port.staged
        let observations = await port.reconciled
        XCTAssertEqual(staged, 0)
        XCTAssertEqual(observations, 0)
    }

    func testOnlyExactPublicationSuppressesAfterReopeningThePrivateStore() async throws {
        let f = try BSTACC0001Tests.Fixture()
        var store = f.source.makeStore()
        _ = try await store.open(f.schema)
        let coordinator = f.coordinator(store)
        let pending = try await f.stage(coordinator)
        let input = try f.input()
        let file = try BootstrapFixture.file(input: input, digest: pending.digest)
        let port = BootstrapTransfer(.init(reference: pending.reference, phase: .pending))
        func bootstrap(_ store: PrivateStore) -> AccountConfigurationBootstrap {
            .init(transfers: .init(owner: port, clock: f.source.clock), clock: f.source.clock,
                  wasPublished: { digest, scope in try await store.accountImportWasPublished(digest: digest, scope: scope, schema: f.schema) },
                  revalidateSource: { _, _ in })
        }
        let pendingResult = try await bootstrap(store).discover(file)
        XCTAssertEqual(pendingResult, .review(file))
        _ = try await f.resume(coordinator, pending.reference)
        try await store.close()

        store = f.source.makeStore()
        _ = try await store.open(f.schema)
        let reopened = bootstrap(store)
        let exact = try await reopened.discover(file)
        XCTAssertEqual(exact, .alreadyPublished)
        let changed = try BootstrapFixture.file(input: input, digest: .init(bytes: Data(repeating: 19, count: 32)))
        let differentBytes = try await reopened.discover(changed)
        XCTAssertEqual(differentBytes, .review(changed))
        let otherScope = try Scope(installationID: file.scope.installationID, accountID: .init(UUID()))
        let other = AccountConfigurationBootstrap.CapturedFile(artifact: file.artifact, operation: file.operation,
            scope: otherScope, generations: .init(account: .init(rawValue: 1)), format: file.format, deadline: file.deadline)
        let differentScope = try await reopened.discover(other)
        XCTAssertEqual(differentScope, .review(other))
        let staged = await port.staged
        XCTAssertEqual(staged, 0)
        try await store.close()
    }

    func testAlreadyPublishedRequiresNoStageOrConsent() async throws {
        let f = try BootstrapFixture()
        let port = BootstrapTransfer(f.status(.pending))
        let bootstrap = f.workflow(port, wasPublished: { digest, scope in digest == f.file.digest && scope == f.file.scope })
        let admission = try await bootstrap.stage(f.file, using: f.input) { request in
            XCTFail("Already published artifact cannot request consent")
            return Self.answer(request)
        }
        XCTAssertEqual(admission, .alreadyPublished)
        let staged = await port.staged
        let observations = await port.reconciled
        XCTAssertEqual(staged, 0)
        XCTAssertEqual(observations, 0)
    }

    func testExistingPendingPreparingAndCancelledAttemptsStayDistinct() async throws {
        let f = try BootstrapFixture()
        for phase in [AccountTransferStatus.Phase.pending, .preparing, .cancelled] {
            let status = f.status(phase)
            let port = BootstrapTransfer(f.status(.pending), prior: status)
            let bootstrap = f.workflow(port)
            let offered = try await bootstrap.discover(f.file)
            XCTAssertEqual(offered, .review(f.file))
            let admitted = try await bootstrap.stage(f.file, using: f.input) { request in
                XCTFail("Existing durable stage must not start a second import")
                return Self.answer(request)
            }
            XCTAssertEqual(admitted, .retained(status))
            let reconciled = await port.reconciled
            let staged = await port.staged
            XCTAssertEqual(reconciled, 1)
            XCTAssertEqual(staged, 0)
        }
    }

    func testChangedFileAndWrongConsentDigestCannotAdmitNewStage() async throws {
        let f = try BootstrapFixture()
        let fence = BootstrapSourceFence()
        let port = BootstrapTransfer(f.status(.pending))
        let bootstrap = f.workflow(port, revalidate: { _, _ in
            if await fence.changed { throw f.failure(.staleGeneration) }
        })
        await expect(.staleGeneration, f) {
            _ = try await bootstrap.stage(f.file, using: f.input) { request in
                await fence.change()
                return Self.answer(request)
            }
        }
        let otherDigest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 2, count: 32))
        let mismatched = BootstrapTransfer(f.status(.pending), promptDigest: otherDigest)
        await expect(.integrityFailure, f) {
            _ = try await f.workflow(mismatched).stage(f.file, using: f.input) { request in
                XCTFail("A consent for different bytes cannot be presented")
                return Self.answer(request)
            }
        }
        let committed = await port.staged
        let otherCommitted = await mismatched.staged
        XCTAssertEqual(committed, 0)
        XCTAssertEqual(otherCommitted, 0)
    }

    func testUnknownStageAndMismatchedReadbackAreNeverRetriedByLaunch() async throws {
        let f = try BootstrapFixture()
        let wrong = try f.status(.pending, digest: .init(bytes: Data(repeating: 2, count: 32)))
        for port in [BootstrapTransfer(f.status(.pending), loseReceipt: true),
                     BootstrapTransfer(wrong, promptDigest: f.file.digest)] {
            let bootstrap = f.workflow(port)
            await expect(.unknownOutcome, f) {
                _ = try await bootstrap.stage(f.file, using: f.input, decisions: Self.answer)
            }
            let staged = await port.staged
            XCTAssertEqual(staged, 1)
        }
    }

    func testExactStageRemainsPendingAndCannotOutliveTheFileAuthority() async throws {
        let f = try BootstrapFixture()
        let port = BootstrapTransfer(f.status(.pending))
        let bootstrap = f.workflow(port)
        let tooLong = try f.makeInput(deadline: .init(instant: .init(uptimeNanoseconds: 50)))
        await expect(.invalidInput, f) {
            _ = try await bootstrap.stage(f.file, using: tooLong, decisions: Self.answer)
        }
        let staged = try await bootstrap.stage(f.file, using: f.input, decisions: Self.answer)
        XCTAssertEqual(staged, .retained(f.status(.pending)))
        let publications = await port.publications
        XCTAssertEqual(publications, 0)
    }

    nonisolated static func answer(_ prompt: AccountImportDecision) -> DecisionAnswer {
        let request = prompt.request
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
    }

    private func expect(_ code: FailureCode, _ fixture: BootstrapFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed bootstrap failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.operationID, fixture.file.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure?.scope, fixture.file.scope, file: file, line: line)
            for value in [fixture.file.digest.hex, fixture.file.operation.attemptID.rawValue.uuidString] {
                XCTAssertFalse(String(describing: error).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(value), file: file, line: line)
            }
        }
    }
}

private struct BootstrapFixture: Sendable {
    let clock = BootstrapClock()
    let file: AccountConfigurationBootstrap.CapturedFile
    let input: ProtectedTransferInput
    private let candidateID = AccountTransferCandidateID(rawValue: UUID())

    init() throws {
        let context = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let scope = try Scope(installationID: .init(UUID()))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
        input = try ProtectedTransferInput(input: .init(id: UUID(), issuer: .appPresentation, intendedConsumer: .accountTransfer,
            purpose: .accountTransfer, operation: context, scope: scope, generations: .init(), deadline: deadline))
        file = try Self.file(input: input, digest: .init(bytes: Data(repeating: 1, count: 32)))
    }

    static func file(input: ProtectedTransferInput, digest: SHA256Digest) throws -> AccountConfigurationBootstrap.CapturedFile {
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("account-bootstrap")),
                                       byteCount: 20, storageReferenceID: UUID())
        return .init(artifact: artifact, operation: input.operation, scope: input.scope, generations: input.generations,
                     format: .legacySideconf, deadline: input.deadline)
    }

    func makeInput(deadline: MonotonicDeadline) throws -> ProtectedTransferInput {
        try .init(input: .init(id: input.id, issuer: .appPresentation, intendedConsumer: .accountTransfer,
            purpose: .accountTransfer, operation: input.operation, scope: input.scope, generations: input.generations,
            deadline: deadline))
    }

    func status(_ phase: AccountTransferStatus.Phase, digest: SHA256Digest? = nil) -> AccountTransferStatus {
        .init(reference: .init(transferID: input.id, candidateID: candidateID, candidateRevision: .init(rawValue: 1),
              operation: input.operation, digest: digest ?? file.digest, scope: input.scope, generations: input.generations, revision: 1),
              phase: phase)
    }

    func workflow(_ port: BootstrapTransfer, wasPublished: @escaping @Sendable (SHA256Digest, Scope) async throws -> Bool = { _, _ in false },
                  revalidate: @escaping @Sendable (AccountConfigurationBootstrap.CapturedFile, MonotonicDeadline) async throws -> Void = { _, _ in })
        -> AccountConfigurationBootstrap {
        .init(transfers: .init(owner: port, clock: clock), clock: clock, wasPublished: wasPublished, revalidateSource: revalidate)
    }

    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: file.operation.operationID,
            attemptID: file.operation.attemptID, scope: file.scope)
    }
}

private struct BootstrapClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor BootstrapSourceFence {
    private(set) var changed = false
    func change() { changed = true }
}

private actor BootstrapTransfer: AccountTransferLifecyclePort {
    let result: AccountTransferStatus
    let prior: AccountTransferStatus?
    let promptDigest: SHA256Digest
    let loseReceipt: Bool
    private(set) var staged = 0
    private(set) var reconciled = 0
    private(set) var publications = 0

    init(_ result: AccountTransferStatus, prior: AccountTransferStatus? = nil,
         promptDigest: SHA256Digest? = nil, loseReceipt: Bool = false) {
        self.result = result
        self.prior = prior
        self.promptDigest = promptDigest ?? result.reference.digest
        self.loseReceipt = loseReceipt
    }

    func stage(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        let request = try DecisionRequest(id: .init(UUID()), operationID: input.operation.operationID,
            attemptID: input.operation.attemptID, generations: input.generations, deadline: input.deadline,
            choices: [.approve, .reject])
        let answer = try await decisions(.init(request: request,
            subject: .artifact(promptDigest, retainedUntil: Date(timeIntervalSince1970: 1))))
        guard answer.choice == .approve else { throw CocoaError(.userCancelled) }
        staged += 1
        if loseReceipt { throw CocoaError(.fileWriteUnknown) }
        return result
    }

    func publish(
        _ pending: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        authenticationDecisions: any DecisionPort,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        publications += 1
        throw CocoaError(.featureUnsupported)
    }

    func reconcileStage(_ input: ProtectedTransferInput, deadline: MonotonicDeadline) async throws -> AccountTransferStatus? {
        reconciled += 1
        return prior
    }
    func reconcilePublication(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus? {
        throw CocoaError(.featureUnsupported)
    }
    func cancel(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus {
        throw CocoaError(.featureUnsupported)
    }
}
