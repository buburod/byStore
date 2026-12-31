@_spi(PrivateStore) import ByStoreDomain
@_spi(ProviderRegistryTransfer)
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import Security
import XCTest
@testable import ByStore

final class BSTAPP0032Tests: XCTestCase {
    func testNativeFreeStartupRetainsSelectedRegistryThroughTheSameWriterAndReopens() async throws {
        let fixture = try RegistryStartupFixture()
        defer { fixture.cleanup() }
        let start = try await fixture.open()
        let authorities = try CheckpointGenerationOwners(installation: start.binding.installationID)
        try await authorities.establish(in: start.binding, clock: fixture.clock)
        let settings = try await start.app.providerSettingsForPresentation(decisions: UnavailableHeadlessDecisionPort())
        XCTAssertNil(settings.providerScope)
        XCTAssertNil(settings.preparation)
        let base = try await start.owners.configuration.snapshot(start.owners.scope)
        let file = try fixture.writePublicRegistry()
        let transfer = try XCTUnwrap(settings.registryTransfer)
        let preview = try await transfer.prepareImport(file, expected: base.id)
        let before = try await start.owners.configuration.selectedProviderRegistryFile(start.owners.scope)
        XCTAssertNil(before)
        await expect(.userRejected) { try await transfer.commit(preview.plan, review: preview) }
        let plan = try fixture.authorize(preview.plan)
        let committed = try await transfer.commit(plan, review: preview)
        XCTAssertEqual(committed.providerRegistry?.entries.map(\.name), ["Review fixture"])
        XCTAssertEqual(committed.revision.rawValue, base.revision.rawValue + 1)
        let reference = try await start.owners.configuration.selectedProviderRegistryFile(start.owners.scope)
        XCTAssertEqual(reference?.operation, preview.operation)
        XCTAssertEqual(reference?.artifact, preview.artifact)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try await start.binding.store.close()

        let reopened = try await fixture.open()
        try await authorities.register(in: reopened.binding, through: reopened.app, clock: fixture.clock)
        let restored = try await reopened.owners.configuration.snapshot(reopened.owners.scope)
        XCTAssertEqual(restored.id, committed.id)
        let registry = try await reopened.owners.registry.ordinaryExport(expected: restored.id)
        XCTAssertFalse(String(decoding: registry.bytes, as: UTF8.self).contains("PRIVATE-RAW-304"))
        let rows = try ProviderSettings.importRegistryJSON(registry.bytes).snapshot.entries
        XCTAssertEqual(rows.map(\.name), ["Review fixture"])
        XCTAssertTrue(rows.first?.isHidden == true)
        try await reopened.binding.store.close()
    }

    func testAbandoningExactReviewAndRejectingWrongInstallationPreserveSourceAndLastGood() async throws {
        let fixture = try RegistryStartupFixture()
        defer { fixture.cleanup() }
        let start = try await fixture.open()
        let base = try await start.owners.configuration.snapshot(start.owners.scope)
        let file = try fixture.writePublicRegistry()
        let before = try Data(contentsOf: file)
        let review = try await start.owners.registry.prepareImport(file, expected: base.id)
        let plan = try fixture.authorize(review.plan)
        await start.owners.registry.discard(review)
        await expect(.staleGeneration) { try await start.owners.registry.commit(plan, review: review) }
        let other = try RegistryStartupFixture()
        defer { other.cleanup() }
        let foreign = try await other.open()
        await expect(.unavailable) { try await foreign.owners.registry.prepareImport(file, expected: base.id) }
        XCTAssertEqual(try Data(contentsOf: file), before)
        let saved = try await start.owners.configuration.snapshot(start.owners.scope)
        XCTAssertEqual(saved, base)
        try await start.binding.store.close()
        try await foreign.binding.store.close()
    }

    func testUnknownSaveCanOnlyReadBackTheOriginalApprovedImport() async throws {
        let fixture = try RegistryStartupFixture()
        defer { fixture.cleanup() }
        let start = try await fixture.open()
        let authorities = try CheckpointGenerationOwners(installation: start.binding.installationID)
        try await authorities.establish(in: start.binding, clock: fixture.clock)
        let base = try await start.owners.configuration.snapshot(start.owners.scope)
        let file = try fixture.writePublicRegistry()
        let transfer = start.owners.registry
        let review = try await transfer.prepareImport(file, expected: base.id)
        let plan = try fixture.authorize(review.plan)
        await start.binding.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { try await transfer.commit(plan, review: review) }
        let retained = await transfer.uncertainImport()
        XCTAssertEqual(retained?.0, review)
        XCTAssertEqual(retained?.1, plan)
        await expect(.unavailable) { try await transfer.prepareImport(file, expected: base.id) }
        let saved = try await transfer.commit(plan, review: review)
        XCTAssertEqual(saved.id, plan.proposedSnapshotID)
        let cleared = await transfer.uncertainImport()
        XCTAssertNil(cleared?.0)
        try await start.binding.store.close()
    }

    func testMissingGenerationReceiptsKeepAnApprovedImportFromChangingTheStore() async throws {
        let fixture = try RegistryStartupFixture()
        defer { fixture.cleanup() }
        let start = try await fixture.open()
        let base = try await start.owners.configuration.snapshot(start.owners.scope)
        let transfer = start.owners.registry
        let review = try await transfer.prepareImport(fixture.writePublicRegistry(), expected: base.id)
        let plan = try fixture.authorize(review.plan)
        await expect(.unavailable) { try await transfer.commit(plan, review: review) }
        let retained = try await start.owners.configuration.selectedProviderRegistryFile(start.owners.scope)
        XCTAssertNil(retained)
        let after = try await start.owners.configuration.snapshot(start.owners.scope)
        XCTAssertEqual(after, base)
        await transfer.discard(review)
        try await start.binding.store.close()
    }

    func testPrivateRegistryRequiresTheAdmittedProtectedRecipient() async throws {
        let fixture = try RegistryStartupFixture()
        defer { fixture.cleanup() }
        let start = try await fixture.open()
        try await CheckpointGenerationOwners(installation: start.binding.installationID)
            .establish(in: start.binding, clock: fixture.clock)
        let base = try await start.owners.configuration.snapshot(start.owners.scope)
        let transfer = start.owners.registry
        let url = fixture.root.appendingPathComponent("private-providers.json")
        try Data(#"{"servers":[{"name":"Private fixture","address":"https://anisette.internal/"}]}"#.utf8).write(to: url)
        let review = try await transfer.prepareImport(url, expected: base.id)
        let saved = try await transfer.commit(fixture.authorize(review.plan), review: review)
        await expect(.userRejected) { try await transfer.ordinaryExport(expected: saved.id) }
        let artifacts = try await start.app.artifactOwners()
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let deadline = try MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: fixture.clock)
        let context = try FrozenContext(operationID: operation.operationID, scope: saved.scope.identity,
            configurationRevision: saved.revision, generations: .init(),
            deadline: OperationDeadline(instant: Date().addingTimeInterval(20)), interactionPolicy: .foreground)
        let recipient = UUID()
        let key = SymmetricKey(size: .bits256)
        let received = ProtectedRegistryDelivery()
        let protected = try ProtectedProviderRegistryExport(configuration: start.owners.configuration, files: artifacts.files,
            installationID: start.binding.installationID, rootID: artifacts.rootID, recipientID: recipient,
            destination: .documentPicker, key: key, clock: fixture.clock) { bytes, _ in received.record(bytes) }
        let consent = ExportProtection(owner: .anisette, purpose: .providerRegistryExport, recipientID: recipient,
            destination: .documentPicker, format: .providerRegistry, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: false, passphrase: nil)
        let lease = try await transfer.protectedExport(expected: saved.id, context: context, operation: operation,
            protection: consent, transfer: protected, deadline: deadline)
        let cleanup = try await protected.handoff(lease)
        XCTAssertNil(cleanup)
        await expect(.staleGeneration) { try await protected.handoff(lease) }
        let encrypted = try XCTUnwrap(received.bytes)
        let prefix = Data("BYSTR-REGISTRY-1".utf8)
        XCTAssertTrue(encrypted.starts(with: prefix))
        let opened = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted.dropFirst(prefix.count)),
                                      using: key, authenticating: prefix)
        XCTAssertEqual(try ProviderSettings.importRegistryJSON(opened).snapshot, saved.providerRegistry)
        try await start.binding.store.close()
    }

    func expect<T>(_ code: FailureCode, _ action: () async throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await action()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("PRIVATE-RAW-304"), file: file, line: line)
        }
    }
}

private final class ProtectedRegistryDelivery: @unchecked Sendable {
    private let lock = NSLock()
    private var received: Data?

    var bytes: Data? { lock.withLock { received } }
    func record(_ bytes: Data) { lock.withLock { received = bytes } }
}

struct RegistryStartupFixture: Sendable {
    let root: URL
    let clock: any MonotonicClock

    init(clock: any MonotonicClock = ProtectedFileSystemClock()) throws {
        self.clock = clock
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.temporaryDirectory
        root = parent.appendingPathComponent("BSTAPP0032-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func open() async throws -> (app: RecoveryStartupComposition, binding: PrivateStore.ApplicationBinding, owners: StartupProviderRegistryOwners) {
        let binding = try PrivateStore.applicationStartup(rootURL: root, clock: clock)
        let app = try RecoveryStartupComposition(clock: clock, makeStore: { binding },
            makeVault: { try ScopedVault(keychain: RegistryReadOnlyKeychain(), clock: $0) },
            makeFiles: { ProtectedFileStore(rootURL: root.appendingPathComponent("Files"),
                                             installationID: $0, clock: $1) }, checkProtection: { true })
        _ = try await app.observe(LaunchInput(sceneReason: .processStart, pendingAction: nil))
        return (app, binding, try await app.providerRegistryOwners())
    }

    func writePublicRegistry(isHidden: Bool = true) throws -> URL {
        let url = root.appendingPathComponent("provider-registry.json")
        try Data(#"{"oda":"PRIVATE-RAW-304","servers":[{"name":"Review fixture","address":"https://provider.example.com/","isHidden":\#(isHidden)}]}"#.utf8)
            .write(to: url)
        return url
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let context = plan.validation.context
        let operation = context.operationID
        let attempt = AttemptID(rawValue: plan.id)
        let request = try DecisionRequest(id: .init(UUID()), operationID: operation, attemptID: attempt,
            generations: context.generations, deadline: .after(nanoseconds: 45_000_000_000, using: clock),
            choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: request.id, operationID: operation, attemptID: attempt,
                                    generations: context.generations, choice: .approve)
        let validation = DecisionValidationContext(operationID: operation, attemptID: attempt, generations: context.generations)
        return try plan.authorizing(ConfigurationChangeAuthorization(plan: plan, request: request,
            answer: answer, validationContext: validation, at: clock.now(),
            expiresAt: min(context.deadline.instant, Date().addingTimeInterval(30))), at: Date())
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private struct RegistryReadOnlyKeychain: ScopedVaultKeychainClient {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.registry-fixture")

    func launchPresenceStatus() -> OSStatus { errSecItemNotFound }
    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult { .failure(errSecInteractionNotAllowed) }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        XCTFail("Provider registry startup must not write Keychain items")
        return .status(errSecUnimplemented)
    }
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        XCTFail("Provider registry startup must not read Keychain bytes")
        return .failure(errSecUnimplemented)
    }
    func delete(account: String) -> OSStatus {
        XCTFail("Provider registry startup must not delete Keychain items")
        return errSecUnimplemented
    }
}
