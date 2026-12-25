@_spi(ProviderRegistryTransfer) import ByStoreDomain
@_spi(ProviderRegistryTransfer) @testable import ByStoreInfrastructure
@_spi(ProviderRegistryTransfer) import ByStoreWorkflows
import CryptoKit
import Darwin
import Foundation
import XCTest

@MainActor
final class BSTANI0010Tests: XCTestCase {
    func testPortableImportUsesAllNineTypedFieldsAndOnlyM02CommitsAndTransitions() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let current = try await fixture.request(operation: 1)
        let frozen = try await fixture.workflow.freeze(for: current)
        let json = Data("""
            {"user_agent":"private-agent-fixture","client_info":"private-client-fixture",
             "deviceUniqueIdentifier":"01234567-89AB-4CDE-8F01-23456789ABCD",
             "localUserID":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
             "custom_locale":"en_US","timeZone":"America/Chicago","xcodeVersion":"fixture-xcode",
             "serialNumber":"private-serial-fixture","routingInfo":"4294967295"}
            """.utf8)
        let plan = try await fixture.workflow.previewImport(json, for: current)
        XCTAssertEqual(plan.validation.effects, [.invalidateGeneration])
        XCTAssertEqual(plan.validation.transitions, [.drain])
        XCTAssertEqual(plan.validation.effectiveChangeIDs.map(\.rawValue).sorted(),
                       (12...20).map { String(format: "SET-%03d", $0) })
        XCTAssertTrue(plan.requiresExplicitAuthorization)
        let before = try await fixture.repo.snapshot(fixture.scope)
        XCTAssertEqual(before.id, current.settingsID)
        await expect(.userRejected) { try await fixture.service.apply(plan) }

        let result = try await fixture.service.apply(fixture.authorize(plan))
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, before.revision.rawValue + 1)
        let events = await fixture.owner.events
        XCTAssertEqual(events, ["drain", "apply"])
        let next = try await fixture.request(operation: 2)
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: next) }
        await fixture.owner.observeActivation()
        let nextFrozen = try await fixture.workflow.freeze(for: next)
        XCTAssertEqual(nextFrozen.values.entries.count, 9)
        XCTAssertEqual(nextFrozen.values.value(for: .customRoutingInfo)?.rawValue, "4294967295")
        XCTAssertEqual(nextFrozen.values.value(for: .clientInfo)?.rawValue, "private-client-fixture")
        XCTAssertEqual(frozen.values.value(for: .clientInfo)?.rawValue, "approved-base-client-fixture")
        XCTAssertNotEqual(frozen.request.settingsID, nextFrozen.request.settingsID)
        XCTAssertFalse(String(reflecting: nextFrozen).contains("private-client-fixture"))
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: current) }
        let replacement = try await fixture.workflow.previewImport(
            Data(#"{"clientInfo":"replacement-client","userAgent":"replacement-agent"}"#.utf8), for: next)
        let updated = try await fixture.service.apply(fixture.authorize(replacement))
        XCTAssertNil(updated.savedSnapshot.setting(try SettingID("SET-020")))
        try await fixture.store.close()
        let reopened = try await fixture.repo.snapshot(fixture.scope)
        XCTAssertEqual(reopened, updated.savedSnapshot)
        try await fixture.store.close()
    }

    func testPortableAliasConflictsWrongTypesAndUnsupportedInputsLeaveLastGood() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        for json in [
            #"["private-sentinel"]"#,
            #"{"clientInfo":"some-client"}"#,
            #"{"clientInfo":"private-sentinel","userAgent":""}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","locale":"invalid___"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","routingInfo":"4294967296"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","deviceUniqueIdentifier":"invalid"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","localUserID":"invalid"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","timeZone":"invalid"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","client_info":"same-or-conflicting"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","locale":false}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","\u0063lientInfo":"duplicate"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","X-Apple-I-MD":"private-sentinel"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","Authorization":"private-sentinel"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","Cookie":"private-sentinel"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","private-sentinel":"unsupported"}"#,
            #"{"clientInfo":"some-client","userAgent":"some-agent","locale":{"private-sentinel":7}}"#
        ] {
            await expect(.invalidInput, redacting: "private-sentinel") {
                try await fixture.workflow.previewImport(Data(json.utf8), for: request)
            }
        }
        let baseline = try await fixture.repo.snapshot(fixture.scope)
        XCTAssertEqual(baseline.id, request.settingsID)
        let events = await fixture.owner.events
        XCTAssertTrue(events.isEmpty)
        try await fixture.store.close()
    }

    func testPortableOrderAliasesNullAndResourceBoundaries() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let documents = [
            #"{"clientInfo":"client","userAgent":"agent","customLocale":"en_US","customTimeZone":null}"#,
            #"{"customTimeZone":null,"customLocale":"en_US","userAgent":"agent","clientInfo":"client"}"#,
            #"{"user_agent":"agent","locale":"en_US","client_info":"client"}"#
        ]
        var plans: [ChangePlan] = []
        for text in documents {
            plans.append(try await fixture.workflow.previewImport(Data(text.utf8), for: request))
        }
        XCTAssertEqual(Set(plans.map(\.proposedSnapshotID)).count, 1)
        let bound = String(repeating: "a", count: 4_096)
        let valid = Data(#"{"clientInfo":"\#(bound)","userAgent":"agent"}"#.utf8)
        _ = try await fixture.workflow.previewImport(valid, for: request)
        let invalid = Data(#"{"clientInfo":"\#(bound)x","userAgent":"agent"}"#.utf8)
        await expect(.invalidInput) { try await fixture.workflow.previewImport(invalid, for: request) }

        let small = Data(documents[0].utf8)
        let exact = small + Data(repeating: 0x20, count: AnisetteHeaderSettings.maximumJSONBytes - small.count)
        _ = try await fixture.workflow.previewImport(exact, for: request)
        await expect(.invalidInput) { try await fixture.workflow.previewImport(exact + Data([0x20]), for: request) }
        try await fixture.store.close()
    }

    func testServerMetadataIsIndependentAndAdoptionOnlyChangesPresentFields() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let initial = try await fixture.request(operation: 1)
        await expect(.unavailable) { try await fixture.workflow.previewServerHeaderAdoption(for: initial) }
        let map = try SettingStringMap(entries: [.init(key: "X-Mme-Client-Info", value: "private-metadata-fixture")])
        let settings: [SettingChange] = [
            .set(.init(stringMap: map), for: .init(id: try SettingID("SET-114"), scope: fixture.scope)),
            .set(try .init(string: "saved-agent"), for: .init(id: try SettingID("SET-013"), scope: fixture.scope))
        ]
        let draft = try ConfigDraft(scope: fixture.scope, baseSnapshotID: initial.settingsID,
                                    context: initial.context, changes: settings)
        let plan = try await fixture.service.preview(draft, expectedRevision: initial.settingsID.revision.rawValue)
        _ = try await fixture.service.apply(fixture.authorize(plan))
        await fixture.owner.observeActivation()
        let request = try await fixture.request(operation: 2)
        let metadata = try await fixture.workflow.serverHeaderMetadata(for: request)
        XCTAssertEqual(metadata, map)
        XCTAssertFalse(String(reflecting: metadata).contains("private-metadata-fixture"))
        let before = try await fixture.workflow.freeze(for: request)
        XCTAssertEqual(before.values.value(for: .clientInfo)?.rawValue, "approved-base-client-fixture")
        let adoption = try await fixture.workflow.previewServerHeaderAdoption(for: request)
        XCTAssertEqual(adoption.validation.effectiveChangeIDs.map(\.rawValue).sorted(), ["SET-012"])
        let result = try await fixture.service.apply(fixture.authorize(adoption))
        XCTAssertEqual(result.savedSnapshot.setting(try SettingID("SET-114"))?.value.stringMapValue, map)
        await fixture.owner.observeActivation()
        let after = try await fixture.workflow.freeze(for: fixture.request(operation: 3))
        XCTAssertEqual(after.values.value(for: .clientInfo)?.rawValue, "private-metadata-fixture")
        XCTAssertEqual(after.values.value(for: .userAgent)?.rawValue, "saved-agent")
        try await fixture.store.close()
    }

    func testFailedStorageDoesNotDrainAndFailedDrainKeepsSavedAndActiveDistinct() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let json = Data(#"{"clientInfo":"candidate-client","userAgent":"candidate-agent"}"#.utf8)
        let plan = try await fixture.workflow.previewImport(json, for: request)
        let authorized = try fixture.authorize(plan)
        await fixture.store.armFaultForTesting(.diskFullBeforeSave)
        await expect(.persistenceFailure) { try await fixture.service.apply(authorized) }
        let saved = try await fixture.repo.snapshot(fixture.scope)
        let events = await fixture.owner.events
        XCTAssertEqual(saved.id, request.settingsID)
        XCTAssertTrue(events.isEmpty)

        await fixture.owner.rejectDrain()
        let outcome = try await fixture.service.apply(authorized)
        XCTAssertEqual(outcome.savedSnapshot.id, plan.proposedSnapshotID)
        XCTAssertNil(outcome.activeRevision)
        XCTAssertEqual(outcome.status, .effectsPending)
        let next = try await fixture.request(operation: 2)
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: next) }
        try await fixture.store.close()
    }

    func testCancellationDeadlineAndForeignGenerationsCannotDeliverAProjection() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let active = try await fixture.workflow.freeze(for: request)
        XCTAssertEqual(active.request.provider, request.provider)
        let gate = HeaderReadGate()
        await fixture.owner.pauseNextRead(using: gate)
        let task = Task { try await fixture.workflow.freeze(for: request) }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { try await task.value }

        let expired = try AnisetteHeaderRequest(provider: request.provider, scope: fixture.scope, settingsID: request.settingsID,
            context: request.context, deadline: MonotonicDeadline(instant: fixture.clock.now()))
        let readCount = await fixture.owner.readCount
        await expect(.deadlineExceeded) { try await fixture.workflow.freeze(for: expired) }
        let expiredReadCount = await fixture.owner.readCount
        XCTAssertEqual(expiredReadCount, readCount)
        await fixture.owner.changeAccountGeneration()
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: request) }
        try await fixture.store.close()
    }

    func testProtectedPortableTransferIsExactRecipientBoundEncryptedAndOneUse() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let key = SymmetricKey(size: .bits256)
        let received = HeaderDeliveries()
        let transfer = try fixture.transfer(key: key) { bytes, _ in received.record(bytes) }
        let operation = fixture.operation(1)
        let global = try Scope(installationID: fixture.scope.identity.installationID)
        let wrongScopes = [
            global,
            try Scope(installationID: global.installationID, accountID: fixture.scope.identity.accountID,
                      deviceID: DeviceID(headerID(109)))
        ]
        for scope in wrongScopes {
            XCTAssertThrowsError(try fixture.protection().validate(operation: operation, scope: scope,
                generations: fixture.generations, at: fixture.clock.now())) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try fixture.protection().validate(operation: operation, scope: request.scope.identity,
            generations: ContextGenerations(), at: fixture.clock.now())) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        await expect(.userRejected) {
            try await fixture.workflow.exportProtected(request, operation: operation,
                protection: fixture.protection(consent: false), transfer: transfer)
        }
        await expect(.userRejected) {
            try await fixture.workflow.exportProtected(request, operation: operation,
                protection: fixture.protection(recipient: UUID()), transfer: transfer)
        }
        let lease = try await fixture.workflow.exportProtected(request, operation: operation,
            protection: fixture.protection(), transfer: transfer)
        XCTAssertEqual(lease.purpose, .anisetteHeaderExport)
        XCTAssertEqual(lease.format, .anisetteHeaderConfiguration)
        XCTAssertEqual(lease.generations, request.context.generations)
        XCTAssertTrue(received.values.isEmpty)
        let cleanup = try await transfer.handoff(lease)
        XCTAssertNil(cleanup)
        await expect(.staleGeneration) { try await transfer.handoff(lease) }
        let output = try XCTUnwrap(received.values.first)
        let header = Data("BYSTR-ANIS-HEADERS-1".utf8)
        XCTAssertEqual(received.values.count, 1)
        XCTAssertTrue(output.starts(with: header))
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains("approved-base-client-fixture"))
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: output.dropFirst(header.count)),
                                    using: key, authenticating: header)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data),
                       ["clientInfo": "approved-base-client-fixture", "userAgent": "approved-base-agent-fixture"])
        _ = try await fixture.workflow.previewImport(data, for: request)
        try await fixture.store.close()
    }

    func testProtectedHandoffRejectsStaleOwnerAndPreservesUncertainRecipientOutcome() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let received = HeaderDeliveries()
        let transfer = try fixture.transfer(key: SymmetricKey(size: .bits256)) { bytes, _ in
            received.record(bytes)
            throw HeaderTestError.recipientOutcomeUnknown
        }
        let lease = try await fixture.workflow.exportProtected(request, operation: fixture.operation(1),
            protection: fixture.protection(), transfer: transfer)
        await fixture.owner.changeAccountGeneration()
        await expect(.staleGeneration) { try await transfer.handoff(lease) }
        XCTAssertTrue(received.values.isEmpty)
        try await transfer.cancel(lease)
        let next = try await fixture.request(operation: 2)
        try await fixture.owner.setBase(for: next)
        let uncertain = try await fixture.workflow.exportProtected(next, operation: fixture.operation(2),
            protection: fixture.protection(), transfer: transfer)
        await expect(.unknownOutcome) { try await transfer.handoff(uncertain) }
        await expect(.staleGeneration) { try await transfer.handoff(uncertain) }
        XCTAssertEqual(received.values.count, 1)
        try await fixture.store.close()
    }

    func testForeignProviderAndAdapterErrorsAreRejectedWithoutLeakingIdentifiers() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let foreign = ProviderScope(installationID: request.provider.installationID, owner: request.provider.owner,
            revision: ProviderRevision(providerID: ProviderID("private-other-provider"),
                configurationRevision: request.provider.revision.configurationRevision,
                generation: request.provider.revision.generation))
        await expect(.staleGeneration, redacting: "private-other-provider") {
            try AnisetteHeaderRequest(provider: foreign, scope: request.scope, settingsID: request.settingsID,
                                      context: request.context, deadline: request.deadline)
        }
        await fixture.owner.failNextRead()
        await expect(.backendFailure, redacting: "private-owner-error-fixture") {
            try await fixture.workflow.freeze(for: request)
        }
        let after = try await fixture.repo.snapshot(fixture.scope)
        XCTAssertEqual(after.id, request.settingsID)
        try await fixture.store.close()
    }

    func testProtectedExportOfPendingSavedRevisionDoesNotRequireActiveService() async throws {
        let fixture = try await HeaderFixture.open()
        defer { fixture.removeFixture() }
        let current = try await fixture.request(operation: 1)
        let plan = try await fixture.workflow.previewImport(
            Data(#"{"clientInfo":"saved-client-fixture","userAgent":"saved-agent-fixture"}"#.utf8), for: current)
        let applied = try await fixture.service.apply(fixture.authorize(plan))
        XCTAssertEqual(applied.status, .effectsPending)
        let saved = try await fixture.request(operation: 2)
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: saved) }

        let key = SymmetricKey(size: .bits256)
        let received = HeaderDeliveries()
        let transfer = try fixture.transfer(key: key) { bytes, _ in received.record(bytes) }
        let lease = try await fixture.workflow.exportProtected(saved, operation: fixture.operation(2),
            protection: fixture.protection(), transfer: transfer)
        _ = try await transfer.handoff(lease)
        let cipher = try XCTUnwrap(received.values.first)
        let header = Data("BYSTR-ANIS-HEADERS-1".utf8)
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: cipher.dropFirst(header.count)),
                                    using: key, authenticating: header)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data),
                       ["clientInfo": "saved-client-fixture", "userAgent": "saved-agent-fixture"])
        await expect(.staleGeneration) { try await fixture.workflow.freeze(for: saved) }
        try await fixture.store.close()
    }

    func testTransferFileWriteAndCleanupFailuresDoNotMasqueradeAsDeliveryOutcomes() async throws {
        let fixture = try await HeaderFixture.open { point in
            if case .write = point { return ENOSPC }
            return nil
        }
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let received = HeaderDeliveries()
        let transfer = try fixture.transfer(key: SymmetricKey(size: .bits256)) { bytes, _ in received.record(bytes) }
        await expect(.backendFailure) {
            try await fixture.workflow.exportProtected(request, operation: fixture.operation(1),
                protection: fixture.protection(), transfer: transfer)
        }
        XCTAssertTrue(received.values.isEmpty)
        let unchanged = try await fixture.repo.snapshot(fixture.scope)
        XCTAssertEqual(unchanged.id, request.settingsID)
        try await fixture.store.close()

        let cleanupFixture = try await HeaderFixture.open { point in
            if case .remove = point { return EIO }
            return nil
        }
        defer { cleanupFixture.removeFixture() }
        let cleanupRequest = try await cleanupFixture.request(operation: 1)
        let cleanupTransfer = try cleanupFixture.transfer(key: SymmetricKey(size: .bits256)) { bytes, _ in received.record(bytes) }
        let lease = try await cleanupFixture.workflow.exportProtected(cleanupRequest, operation: cleanupFixture.operation(1),
            protection: cleanupFixture.protection(), transfer: cleanupTransfer)
        let cleanupFailure = try await cleanupTransfer.handoff(lease)
        XCTAssertEqual(cleanupFailure?.code, .backendFailure)
        XCTAssertEqual(received.values.count, 1)
        await expect(.staleGeneration) { try await cleanupTransfer.handoff(lease) }
        try await cleanupFixture.store.close()
    }

    func testInterruptedStageKeepsExactUnknownOutcomeAndCannotBeRecreated() async throws {
        let publication = HeaderStageGate()
        let fixture = try await HeaderFixture.open { point in
            if case .rename = point { return publication.blockFirstRename() }
            return nil
        }
        defer { fixture.removeFixture() }
        let request = try await fixture.request(operation: 1)
        let received = HeaderDeliveries()
        let transfer = try fixture.transfer(key: SymmetricKey(size: .bits256)) { bytes, _ in received.record(bytes) }
        let operation = fixture.operation(1)
        let task = Task {
            try await fixture.workflow.exportProtected(request, operation: operation,
                protection: fixture.protection(), transfer: transfer)
        }
        let reached = await publication.waitForRename()
        task.cancel()
        publication.releaseRename()
        XCTAssertTrue(reached)
        do {
            _ = try await task.value
            XCTFail("An interrupted stage requires reconciliation.")
        } catch let error as Failure {
            XCTAssertEqual(error.code, .unknownOutcome)
            XCTAssertEqual(error.effectCertainty, .unknown)
            XCTAssertEqual(error.operationID, operation.operationID)
            XCTAssertEqual(error.attemptID, operation.attemptID)
        }
        await expect(.userRejected) {
            try await fixture.workflow.exportProtected(request, operation: operation,
                protection: fixture.protection(), transfer: transfer)
        }
        XCTAssertEqual(publication.renameCount, 1)
        XCTAssertTrue(received.values.isEmpty)
        try await fixture.store.close()
    }

    private func expect<T>(
        _ code: FailureCode, redacting sentinel: String? = nil,
        file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> T
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            if let sentinel {
                XCTAssertFalse(String(describing: error).contains(sentinel), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(sentinel), file: file, line: line)
            }
        }
    }
}

private struct HeaderFixture: Sendable {
    let root: URL
    let scope: SettingScope
    let generations: ContextGenerations
    let store: PrivateStore
    let repo: ConfigurationRepository
    let service: ConfigurationService
    let files: ProtectedFileStore
    let owner: HeaderOwner
    let workflow: AnisetteHeaderCustomization
    let clock = HeaderClock()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000_000_000))
    let recipient = headerID(101)
    let protectedRoot = headerID(102)

    static func open(fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil) async throws -> Self {
        let fixture = try Self(fault: fault)
        try await fixture.owner.setBase(for: fixture.request(operation: 0))
        return fixture
    }

    private init(fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)?) throws {
        let installation = InstallationID(UUID())
        let identity = try Scope(installationID: installation, accountID: AccountID(headerID(103)))
        scope = try SettingScope(identity: identity, providerID: ProviderID("private-provider-fixture"))
        generations = ContextGenerations(account: AccountGeneration(rawValue: 5))
        let temporaryRoot = ProcessInfo.processInfo.environment["BYSTORE_ANI0010_FIXTURE_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = temporaryRoot.resolvingSymlinksInPath().appendingPathComponent("BSTANI0010-" + UUID().uuidString, isDirectory: true)
        let storeDirectory = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        store = PrivateStore(rootURL: storeDirectory, installationID: installation, clock: clock, writerAuthorized: true)
        files = ProtectedFileStore(rootURL: root.appendingPathComponent("files", isDirectory: true),
                                   installationID: installation, clock: clock, fault: fault)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: headerID(104)), version: 15, minimumReadableVersion: 1)
        let settings = try SettingSchema(descriptors: ProviderSettings.configurationDescriptors())
        repo = ConfigurationRepository(store: store, schema: schema, settingSchema: settings,
            currentGenerations: generations, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [identity: generations], clock: clock))
        owner = HeaderOwner()
        service = try ConfigurationService(repository: repo, schema: settings,
            ownerPorts: [.init(owner: .anisette, port: owner)])
        workflow = AnisetteHeaderCustomization(configuration: service, owner: owner, clock: clock)
    }

    func removeFixture() { try? FileManager.default.removeItem(at: root) }

    func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(headerID(value)), attemptID: AttemptID(headerID(30 + value)))
    }

    func request(operation value: UInt8) async throws -> AnisetteHeaderRequest {
        let snapshot = try await repo.snapshot(scope)
        let providerKey = try XCTUnwrap(scope.providerID)
        let account = try XCTUnwrap(scope.identity.accountID)
        let revision = ProviderRevision(providerID: providerKey,
            configurationRevision: ProviderConfigurationRevision(rawValue: snapshot.revision.rawValue + 1),
            generation: ProviderGeneration(rawValue: snapshot.revision.rawValue + 5))
        let provider = ProviderScope(installationID: scope.identity.installationID, owner: .account(account), revision: revision)
        let context = try FrozenContext(operationID: operation(value).operationID, scope: scope.identity,
            configurationRevision: snapshot.revision, generations: generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        return try AnisetteHeaderRequest(provider: provider, scope: scope, settingsID: snapshot.id, context: context, deadline: deadline)
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let context = plan.validation.context
        let request = try DecisionRequest(id: DecisionID(headerID(105)), operationID: context.operationID,
            attemptID: AttemptID(headerID(106)), generations: context.generations, deadline: deadline, choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID,
            attemptID: request.attemptID, generations: request.generations, choice: .approve)
        let validation = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                    generations: request.generations)
        let consent = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: answer,
            validationContext: validation, at: clock.now(), expiresAt: context.deadline.instant)
        return try plan.authorizing(consent, at: Date())
    }

    func protection(consent: Bool = true, recipient: UUID? = nil) -> ExportProtection {
        ExportProtection(owner: .anisette, purpose: .anisetteHeaderExport,
            recipientID: recipient ?? self.recipient, destination: .documentPicker,
            format: .anisetteHeaderConfiguration, mode: .encrypted, explicitConsent: consent,
            requiresPassphrase: false, passphrase: nil)
    }

    func transfer(
        key: SymmetricKey, deliver: @escaping @Sendable (Data, ExportLease) throws -> Void
    ) throws -> ProtectedProviderRegistryExport {
        try ProtectedProviderRegistryExport(configuration: repo, files: files, scope: scope,
            headerOwner: owner, rootID: protectedRoot, recipientID: recipient, destination: .documentPicker,
            key: key, clock: clock, deliver: deliver)
    }
}

private actor HeaderOwner: AnisetteHeaderBaseReader, ConfigurationOwnerTransitionPort {
    private var active: AnisetteHeaderBase?
    private var approved: AnisetteHeaderBase?
    private var reject = false
    private var gate: HeaderReadGate?
    private var failRead = false
    private(set) var events: [String] = []
    private(set) var readCount = 0

    func setBase(for request: AnisetteHeaderRequest) throws {
        let values = try ProviderHeaderOverrides(entries: [
            .init(field: .clientInfo, value: ProviderHeaderValue(rawValue: "approved-base-client-fixture")),
            .init(field: .userAgent, value: ProviderHeaderValue(rawValue: "approved-base-agent-fixture"))
        ])
        approved = AnisetteHeaderBase(provider: request.provider, settingsID: request.settingsID,
                                      generations: request.context.generations, values: values)
        active = approved
    }

    func changeAccountGeneration() {
        guard let base = approved else { return }
        approved = AnisetteHeaderBase(provider: base.provider, settingsID: base.settingsID,
                                      generations: ContextGenerations(account: AccountGeneration(rawValue: 55)),
                                      values: base.values)
        active = approved
    }

    func activeHeaderBase(for request: AnisetteHeaderRequest) async throws -> AnisetteHeaderBase? {
        readCount += 1
        if failRead {
            failRead = false
            throw NSError(domain: "private-owner-error-fixture", code: 9)
        }
        if let gate {
            self.gate = nil
            await gate.pause()
        }
        return active
    }

    func approvedHeaderBase(for request: AnisetteHeaderRequest) -> AnisetteHeaderBase? {
        approved
    }

    func observeActivation() { active = approved }

    func pauseNextRead(using gate: HeaderReadGate) { self.gate = gate }
    func failNextRead() { failRead = true }
    func rejectDrain() { reject = true }

    func drain(_ request: ConfigurationOwnerChangeRequest) throws {
        events.append("drain")
        if reject {
            throw Failure(classification: .init(domain: .configuration, code: .unavailable, phase: .cleaning,
                retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .none))
        }
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) {
        events.append("apply")
        if let base = approved {
            let revision = request.targetSnapshotID.revision
            let provider = ProviderScope(installationID: base.provider.installationID, owner: base.provider.owner,
                revision: ProviderRevision(providerID: base.provider.providerID,
                    configurationRevision: ProviderConfigurationRevision(rawValue: revision.rawValue + 1),
                    generation: ProviderGeneration(rawValue: revision.rawValue + 5)))
            approved = AnisetteHeaderBase(provider: provider, settingsID: request.targetSnapshotID,
                                          generations: base.generations, values: base.values)
        }
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) { events.append("restart") }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) throws -> ConfigurationObservation {
        events.append("reprobe")
        throw HeaderTestError.unexpectedAutomaticReprobe
    }
}

private struct HeaderClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10) }
}

private actor HeaderReadGate {
    private var arrival: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { waiting in
            continuation = waiting
            arrival?.resume()
            arrival = nil
        }
    }

    func wait() async {
        if continuation != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private final class HeaderStageGate: @unchecked Sendable {
    private let lock = NSLock()
    private let arrived = DispatchSemaphore(value: 0)
    private let proceed = DispatchSemaphore(value: 0)
    private var renames = 0

    var renameCount: Int { lock.withLock { renames } }

    func blockFirstRename() -> Int32? {
        let first = lock.withLock {
            renames += 1
            return renames == 1
        }
        guard first else { return nil }
        arrived.signal()
        return proceed.wait(timeout: .now() + .seconds(10)) == .success ? nil : EIO
    }

    func waitForRename() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: self.arrived.wait(timeout: .now() + .seconds(10)) == .success)
            }
        }
    }

    func releaseRename() { proceed.signal() }
}

private final class HeaderDeliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var data: [Data] = []
    var values: [Data] { lock.withLock { data } }
    func record(_ bytes: Data) { lock.withLock { data.append(bytes) } }
}

private enum HeaderTestError: Error {
    case recipientOutcomeUnknown
    case unexpectedAutomaticReprobe
}

private func headerID(_ value: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 3, value))
}
