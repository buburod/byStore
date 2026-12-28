@_spi(AccountTransfer) import ByStoreDomain
@_spi(AccountTransfer) import ByStoreWorkflows
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTBAK0007Tests: XCTestCase {
    func testProtectedBSTXExportReopensThroughOneUseM17Lease() async throws {
        let f = try AccountBackupFixture()
        let manager = FileManager.default
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let parent = configured ?? manager.temporaryDirectory.resolvingSymlinksInPath().path
        let directory = URL(fileURLWithPath: parent.hasPrefix("/var/") ? "/private" + parent : parent, isDirectory: true)
        let root = directory.appendingPathComponent("account-export-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let source = AccountBackupOutputSource()
        let registry = ProtectedFileExportLeaseRegistry(clock: f.clock)
        let files = ProtectedFileStore(rootURL: root, installationID: f.scope.installationID,
                                       sourceAccess: source, exportLeases: registry, clock: f.clock)
        let rootID = UUID()
        let fileAuthority = try FileScope(rootID: rootID, owner: .accountTransfer, operation: f.operation,
            scope: f.scope, generations: f.generations, allowedActions: [.read, .write, .delete], deadline: f.deadline)
        let workflow = f.workflow(stageExport: { authority, protection, handoff in
            let encrypted = try f.envelope()
            let outputID = UUID()
            let digest = try sha256(encrypted)
            let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("account-transfer")),
                                           byteCount: UInt64(encrypted.count), storageReferenceID: outputID)
            source.set(artifact, encrypted: encrypted)
            let stage = try ProtectedFileStage(id: outputID, source: .artifact(artifact), operation: authority.operation,
                scope: authority.scope, generations: authority.generations, digest: digest,
                byteCount: artifact.byteCount, deadline: authority.deadline)
            let result = try await files.files(.stage(stage), authorization: fileAuthority)
            guard case .staged(let file) = result.outcome, file.id == outputID, file.digest == digest else {
                throw AccountBackupSyntheticError()
            }
            return try f.lease(protection: protection, handoff: handoff, output: file.id, root: file.rootID)
        })
        let lease = try await workflow.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
        XCTAssertEqual(lease.rootID, rootID)
        XCTAssertEqual(lease.format, .accountTransfer)
        XCTAssertEqual(lease.owner, .accountTransfer)
        XCTAssertEqual(lease.recipientID, f.protection.recipientID)
        XCTAssertFalse(String(reflecting: lease).contains(f.protection.recipientID.uuidString))
        try registry.claim(lease, authorization: f.authority, at: f.clock.now())
        let verify: @Sendable (UnsafeRawBufferPointer) throws -> Void = { bytes in
            let envelope = Data(bytes)
            XCTAssertTrue(envelope.starts(with: Data([0x42, 0x53, 0x54, 0x58, 0, 1, 2])))
            XCTAssertNil(envelope.range(of: Data(AccountBackupFixture.email.utf8)))
            guard case .account(let payload) = try BSTXCodec.openPayload(envelope, expectedKind: .account,
                    passwordUTF8: AccountBackupFixture.password, context: f.codecContext) else {
                return XCTFail("Expected an authenticated account payload")
            }
            XCTAssertEqual(payload.email.rawValue, AccountBackupFixture.email)
            XCTAssertNil(payload.applePassword)
            XCTAssertNil(payload.identity)
            XCTAssertNil(payload.providerState)
            XCTAssertThrowsError(try BSTXCodec.openPayload(envelope, expectedKind: .pairing,
                passwordUTF8: AccountBackupFixture.password, context: f.codecContext))
        }
        try await files.withExportOutput(lease, authorization: fileAuthority, using: verify)
        XCTAssertThrowsError(try registry.claim(lease, authorization: f.authority, at: f.clock.now())) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testRejectsWrongPurposeUnprotectedExportAndMissingConsentBeforeStaging() async throws {
        let f = try AccountBackupFixture()
        let workflow = f.workflow(stageExport: { _, _, _ in
            XCTFail("An invalid grant must not stage output")
            throw AccountBackupSyntheticError()
        })
        let cases: [(ExportProtection, FailureCode)] = [
            (f.policy(consent: false), .userRejected), (f.policy(mode: .sanitized), .userRejected),
            (f.policy(requiresPassphrase: false), .userRejected), (f.policy(includePassphrase: false), .invalidInput),
            (f.policy(destination: .helperTransfer), .invalidInput),
            (ExportProtection(owner: .pairing, purpose: .pairingExport, recipientID: UUID(),
                destination: .shareBridge, format: .pairingRecord, mode: .encrypted, explicitConsent: true,
                requiresPassphrase: true, passphrase: f.passphrase), .userRejected)
        ]
        for (policy, code) in cases {
            await expect(code, fixture: f) {
                _ = try await workflow.prepareExport(policy, authorization: f.authority, handoffID: f.handoff)
            }
        }
        let wrong = try VaultScope(owner: .accountTransfer, operation: f.operation, scope: f.scope,
            generations: .init(account: .init(rawValue: 9)), allowedActions: [.export],
            allowedPurposes: [.accountTransfer], deadline: f.deadline)
        await expect(.staleGeneration, fixture: f) {
            _ = try await workflow.prepareExport(f.protection, authorization: wrong, handoffID: f.handoff)
        }
    }

    func testMismatchedHandoffOrExtendedLeaseKeepsTheOriginalAttemptForReconciliation() async throws {
        let f = try AccountBackupFixture()
        for changeHandoff in [true, false] {
            let workflow = f.workflow(stageExport: { _, protection, handoff in
                try f.lease(protection: protection, handoff: changeHandoff ? UUID() : handoff,
                    deadline: changeHandoff ? f.deadline : .init(instant: .init(uptimeNanoseconds: 201)))
            })
            let error = await expect(.unknownOutcome, fixture: f) {
                _ = try await workflow.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
            }
            XCTAssertEqual(error?.classification.recoveryAction, .reconcileEffect)
        }
    }

    func testExportExpiryAndApplePasswordReuseDoNotAuthorizeDelivery() async throws {
        let f = try AccountBackupFixture()
        let reuse = f.workflow(stageExport: { _, _, _ in
            _ = try f.envelope(knownApplePassword: AccountBackupFixture.password)
            XCTFail("The codec must reject the known Apple password")
            throw AccountBackupSyntheticError()
        })
        await expect(.userRejected, fixture: f) {
            _ = try await reuse.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
        }
        let expired = f.workflow(stageExport: { _, protection, handoff in
            let result = try f.lease(protection: protection, handoff: handoff)
            f.clock.expire()
            return result
        })
        await expect(.unknownOutcome, fixture: f) {
            _ = try await expired.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
        }
        await expect(.deadlineExceeded, fixture: f) {
            _ = try await expired.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
        }
    }

    func testRevokedExportAuthorityCannotReleaseAStagedLease() async throws {
        let f = try AccountBackupFixture()
        let grant = AccountBackupExportGrant()
        let workflow = f.workflow(revalidateExport: { _ in try await grant.check() },
                                  stageExport: { _, protection, handoff in
            let lease = try f.lease(protection: protection, handoff: handoff)
            await grant.revoke()
            return lease
        })
        await expect(.unknownOutcome, fixture: f) {
            _ = try await workflow.prepareExport(f.protection, authorization: f.authority, handoffID: f.handoff)
        }
        let count = await grant.checks
        XCTAssertEqual(count, 2)
    }

    func testExplicitBSTXAndLegacyImportsOnlyStagePendingCandidates() async throws {
        let f = try AccountBackupFixture()
        let legacy = try AccountBackupFixture.legacy()
        for (bytes, password, format) in [(try f.envelope(), AccountBackupFixture.password, AccountTransferFormat.bstxV1),
                                         (legacy, AccountBackupFixture.legacyPassword, .legacySideconf)] {
            let owner = f.inspector(bytes, password: password)
            let workflow = f.workflow(owner: owner)
            let result = try await workflow.stageImport(f.input, format: format, decisions: unexpectedDecision)
            XCTAssertEqual(result.phase, .pending)
            XCTAssertEqual(result.reference.transferID, f.input.id)
            XCTAssertEqual(result.reference.scope, f.scope)
            XCTAssertEqual(result.reference.generations, f.generations)
            XCTAssertEqual(result.reference.digest, try sha256(bytes))
            let formats = await owner.formats
            let publications = await owner.publications
            XCTAssertEqual(formats, [format])
            XCTAssertEqual(publications, 0)
        }
    }

    func testWrongPasswordsAndWrongKindsNeverFallBackOrPublish() async throws {
        let f = try AccountBackupFixture()
        let authenticatedPairingKind = try BSTXCodec.seal(Data([1, 2, 3]), kind: .pairing,
            passwordUTF8: AccountBackupFixture.password, context: f.codecContext)
        let legacy = try AccountBackupFixture.legacy()
        let wrong = Data("private-sentinel-wrong".utf8)
        let cases: [(Data, Data, AccountTransferFormat, FailureCode)] = [
            (try f.envelope(), wrong, .bstxV1, .integrityFailure), (legacy, wrong, .legacySideconf, .integrityFailure),
            (legacy, AccountBackupFixture.legacyPassword, .bstxV1, .invalidInput),
            (authenticatedPairingKind, AccountBackupFixture.password, .bstxV1, .invalidInput),
            (Data(#"{"email":"private-sentinel@example.invalid"}"#.utf8), wrong, .legacySideconf, .invalidInput)
        ]
        for (bytes, password, format, code) in cases {
            let owner = f.inspector(bytes, password: password)
            await expect(code, fixture: f) {
                _ = try await f.workflow(owner: owner).stageImport(f.input, format: format, decisions: unexpectedDecision)
            }
            let formats = await owner.formats
            let publications = await owner.publications
            XCTAssertEqual(formats, [format])
            XCTAssertEqual(publications, 0)
        }
    }

    func testInvalidAuthenticatedPayloadAndInterruptedOwnerStagePreserveLastGood() async throws {
        let f = try AccountBackupFixture()
        let partial = Data(#"{"version":1,"email":"private-sentinel@example.invalid","identity":{"unexpected":1}}"#.utf8)
        let bytes = try BSTXCodec.seal(partial, kind: .account, passwordUTF8: AccountBackupFixture.password, context: f.codecContext)
        let invalid = f.inspector(bytes)
        await expect(.invalidInput, fixture: f) {
            _ = try await f.workflow(owner: invalid).stageImport(f.input, format: .bstxV1, decisions: unexpectedDecision)
        }
        let interrupted = f.inspector(try f.envelope(), interrupted: true)
        let error = await expect(.unknownOutcome, fixture: f) {
            _ = try await f.workflow(owner: interrupted).stageImport(f.input, format: .bstxV1, decisions: unexpectedDecision)
        }
        XCTAssertEqual(error?.classification.effectCertainty, .unknown)
        let active = await interrupted.activeRevision
        let publications = await interrupted.publications
        XCTAssertEqual(active, 17)
        XCTAssertEqual(publications, 0)
    }

    func testCancellationAfterStageRequiresReadbackAndExpiredInputIsNotRead() async throws {
        let f = try AccountBackupFixture()
        let owner = f.inspector(try f.envelope(), cancelAfterStaging: true)
        let workflow = f.workflow(owner: owner)
        let failure = await Task { () -> Failure? in
            do { _ = try await workflow.stageImport(f.input, format: .bstxV1, decisions: unexpectedDecision); return nil }
            catch { return error as? Failure }
        }.value
        XCTAssertEqual(failure?.code, .unknownOutcome)
        XCTAssertEqual(failure?.operationID, f.operation.operationID)
        let retained = await owner.pending
        XCTAssertEqual(retained?.reference.transferID, f.input.id)
        let publications = await owner.publications
        XCTAssertEqual(publications, 0)

        let unstarted = f.inspector(try f.envelope())
        f.clock.expire()
        await expect(.deadlineExceeded, fixture: f) {
            _ = try await f.workflow(owner: unstarted).stageImport(f.input, format: .bstxV1, decisions: unexpectedDecision)
        }
        let formats = await unstarted.formats
        XCTAssertTrue(formats.isEmpty)
    }

    @discardableResult
    private func expect(_ code: FailureCode, fixture: AccountBackupFixture, file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async -> Failure? {
        do {
            try await body()
            XCTFail("Expected an account transfer failure", file: file, line: line)
            return nil
        } catch {
            let typed = error as? Failure
            XCTAssertEqual(typed?.code, code, file: file, line: line)
            XCTAssertEqual(typed?.operationID, fixture.operation.operationID, file: file, line: line)
            XCTAssertEqual(typed?.attemptID, fixture.operation.attemptID, file: file, line: line)
            XCTAssertEqual(typed?.scope, fixture.scope, file: file, line: line)
            for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                XCTAssertFalse(diagnostic.contains("private-sentinel"), file: file, line: line)
                XCTAssertFalse(diagnostic.contains("private-v2@example.invalid"), file: file, line: line)
            }
            return typed
        }
    }
}

private struct AccountBackupFixture: Sendable {
    static let email = "private-sentinel@example.invalid"
    static let password = Data("private-sentinel-portability-passphrase".utf8)
    static let legacyPassword = Data("synthetic transfer passphrase".utf8)
    let clock = AccountBackupTestClock()
    let scope: Scope
    let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    let generations = ContextGenerations(account: .init(rawValue: 4))
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))
    let recipient = UUID()
    let handoff = UUID()
    let authority: VaultScope
    let input: ProtectedTransferInput
    let passphrase: SecretInput

    init() throws {
        scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()))
        authority = try VaultScope(owner: .accountTransfer, operation: operation, scope: scope, generations: generations,
                                   allowedActions: [.export], allowedPurposes: [.accountTransfer], deadline: deadline)
        input = try ProtectedTransferInput(input: SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accountTransfer,
            purpose: .accountTransfer, operation: operation, scope: scope, generations: generations, deadline: deadline))
        passphrase = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accountTransfer,
            purpose: .exportPassphrase, operation: operation, scope: scope, generations: generations, deadline: deadline)
    }

    var codecContext: BSTXCodec.Context { .init(operation: operation, scope: scope, deadline: deadline, clock: clock) }
    var protection: ExportProtection { policy() }

    func policy(consent: Bool = true, requiresPassphrase: Bool = true, includePassphrase: Bool = true,
                destination: ExportProtection.Destination = .documentPicker,
                mode: ExportProtection.Mode = .encrypted) -> ExportProtection {
        ExportProtection(owner: .accountTransfer, purpose: .accountTransfer, recipientID: recipient, destination: destination,
            format: .accountTransfer, mode: mode, explicitConsent: consent, requiresPassphrase: requiresPassphrase,
            passphrase: includePassphrase ? passphrase : nil)
    }

    func lease(protection: ExportProtection, handoff: UUID, output: UUID = UUID(), root: UUID = UUID(),
               deadline: MonotonicDeadline? = nil) throws -> ExportLease {
        try ExportLease(id: UUID(), stagedOutputID: output, rootID: root, handoffID: handoff, owner: .accountTransfer,
            protection: protection, operation: operation, scope: scope, generations: generations,
            deadline: deadline ?? self.deadline, issuedAt: clock.now())
    }

    func envelope(knownApplePassword: Data? = nil) throws -> Data {
        let value = try BSTXCodec.AccountPayload(email: .init(rawValue: Self.email), applePassword: nil,
                                                 identity: nil, providerState: nil)
        return try BSTXCodec.seal(.account(value), passwordUTF8: Self.password, context: codecContext,
                                  knownApplePasswordUTF8: knownApplePassword)
    }

    func inspector(_ bytes: Data, password: Data = AccountBackupFixture.password, interrupted: Bool = false,
                   cancelAfterStaging: Bool = false) -> AccountBackupImportProbe {
        AccountBackupImportProbe(source: .init(input: input, bytes: bytes, password: password), clock: clock,
                                 interrupted: interrupted, cancelAfterStaging: cancelAfterStaging)
    }

    func workflow(owner: AccountBackupImportProbe? = nil,
                  revalidateExport: (@Sendable (VaultScope) async throws -> Void)? = nil,
                  stageExport: @escaping @Sendable (VaultScope, ExportProtection, UUID) async throws -> ExportLease = { _, _, _ in
                      throw AccountBackupSyntheticError()
                  }) -> AccountBackupExportImport {
        let imports = AccountTransferCoordinator(owner: owner ?? inspector(Data()), clock: clock)
        return AccountBackupExportImport(imports: imports, clock: clock, revalidateExport: revalidateExport ?? { selected in
            XCTAssertEqual(selected, authority)
        }, stageBSTXAccount: stageExport)
    }

    // Independently generated SideStore-compatible fixture also used by the
    // producer's compatibility suite. It contains synthetic account values.
    static func legacy() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: """
            MTExMTExMTExMTExMTExMVFRUVFRUVFRUVFRUU04WIFiFmkXuQUzWy+/WF1HtScyxiAsKRHTOt+vrteQ66dFFCHf
            OFysw8GF2MJEzts2Mu33ariycxai2mvKmCoVC0gMwAMtK3fjdScOV1TtnNk/5yLxpT+I+HN3gFQ1pJAL6m1SbqtX
            Zm0Qf74grVqxWicHd0KsIqjnKiwYWPf2sImeJYZXaEwIfGVWcjdKBpuZ4XmDTj9PgKvi28wS9/61Ge+ohbu1jZE8
            RQtTR6IqIeuPNEwvdmLj4nLCVvl72kTgZQ/uR4jOs0H1oT+AHiWyZ3SMMRLmb4++Fjwy9AXG5tvpqJUKm6AZkxzW
            6peTsR+fopqdHL2iuImwcZrOAQwwVqznn+4RxNofljUNY4RU1zo=
            """, options: .ignoreUnknownCharacters))
    }
}

private actor AccountBackupImportProbe: AccountTransferLifecyclePort {
    let source: AccountBackupImportSource
    let clock: AccountBackupTestClock
    let interrupted: Bool
    let cancelAfterStaging: Bool
    private(set) var formats: [AccountTransferFormat] = []
    private(set) var pending: AccountTransferStatus?
    private(set) var publications = 0
    private(set) var activeRevision = 17

    init(source: AccountBackupImportSource, clock: AccountBackupTestClock, interrupted: Bool, cancelAfterStaging: Bool) {
        self.source = source
        self.clock = clock
        self.interrupted = interrupted
        self.cancelAfterStaging = cancelAfterStaging
    }

    func stage(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        formats.append(format)
        let inspected = try AccountTransferInspection.inspect(input, format: format, source: source, clock: clock)
        let reference = PendingAccountImportReference(transferID: input.id, candidateID: .init(rawValue: UUID()),
            candidateRevision: .init(rawValue: 1), operation: input.operation, digest: inspected.digest,
            scope: input.scope, generations: input.generations, revision: 1)
        let status = AccountTransferStatus(reference: reference, phase: .pending)
        pending = status
        if interrupted { throw AccountBackupSyntheticError() }
        if cancelAfterStaging { withUnsafeCurrentTask { $0?.cancel() } }
        return status
    }

    func publish(_ pending: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
                 authenticationDecisions: any DecisionPort,
                 decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer) async throws
        -> AccountTransferStatus {
        publications += 1
        activeRevision += 1
        throw AccountBackupSyntheticError()
    }

    func reconcileStage(_ input: ProtectedTransferInput, deadline: MonotonicDeadline) async throws -> AccountTransferStatus? { pending }
    func reconcilePublication(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws
        -> AccountTransferStatus? { self.pending }
    func cancel(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus {
        throw AccountBackupSyntheticError()
    }
}

private struct AccountBackupImportSource: ProtectedAccountTransferSourceAccess {
    let input: ProtectedTransferInput
    let bytes: Data
    let password: Data

    func withProtectedAccountTransfer(
        _ selected: ProtectedTransferInput, using body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void
    ) throws {
        guard selected == input else { throw AccountBackupSyntheticError() }
        try bytes.withUnsafeBytes { bytes in try password.withUnsafeBytes { try body(bytes, $0) } }
    }
}

private final class AccountBackupOutputSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var staged: [ArtifactRef: Data] = [:]

    func set(_ artifact: ArtifactRef, encrypted: Data) { lock.withLock { staged[artifact] = encrypted } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard authorization.owner == .accountTransfer, case .artifact(let artifact) = source,
              let bytes = lock.withLock({ staged[artifact] }) else { throw AccountBackupSyntheticError() }
        try bytes.withUnsafeBytes(body)
    }
}

private final class AccountBackupTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 100

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
    func expire() { lock.withLock { value = 200 } }
}

private actor AccountBackupExportGrant {
    private var current = true
    private(set) var checks = 0

    func check() throws {
        checks += 1
        guard current else { throw AccountBackupSyntheticError() }
    }

    func revoke() { current = false }
}

private struct AccountBackupSyntheticError: Error, CustomStringConvertible {
    var description: String { "private-sentinel-descriptor failure" }
}

private func unexpectedDecision(_ request: AccountImportDecision) async throws -> DecisionAnswer {
    throw AccountBackupSyntheticError()
}

private func sha256(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
    try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
}
