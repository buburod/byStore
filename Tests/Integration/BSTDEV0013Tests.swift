import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import Security
import XCTest

@MainActor
final class BSTDEV0013Tests: XCTestCase {
    func testReadOnlyInspectionAndExplicitSuppressionUseExactSHAAndM02Plan() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("active"), in: f.context(), activate: true)
        let other = try await stack.seed(f.bytes("other"), in: f.context())
        let before = try await stack.inspect()
        XCTAssertTrue(before.requiresEditWarning(for: active))
        XCTAssertTrue(before.requiresEditWarning(for: other))
        XCTAssertFalse(before.inventory.isPairingReset)

        let context = f.context()
        let approval = try f.approval(before.configurationID, generations: context.generations)
        let applied = try await stack.workflow.suppressWarning(for: active, in: context, expected: before.configurationID,
                                                                approval: approval)
        let result = try XCTUnwrap(applied)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, before.configurationID.revision.rawValue + 1)
        let after = try await stack.inspect()
        XCTAssertFalse(after.requiresEditWarning(for: active))
        XCTAssertTrue(after.requiresEditWarning(for: other))
        XCTAssertEqual(after.inventory.selection, before.inventory.selection)
        XCTAssertEqual(after.inventory.records, before.inventory.records)
        let repeatResult = try await stack.workflow.suppressWarning(for: active, in: context,
                                                                   expected: after.configurationID,
                                                                   approval: f.approval(after.configurationID, generations: context.generations))
        XCTAssertNil(repeatResult)
        let effects = await f.effects.events
        XCTAssertEqual(effects, ["drain", "apply"])
        let plans = await f.effects.plans
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans.first?.owner, .deviceConnectivity)
        XCTAssertEqual(plans.first?.effects, [.ownerManaged])
        XCTAssertEqual(plans.first?.transitions, [.drain])
        XCTAssertEqual(plans.first?.context.scope, f.scope)
        await failure(.staleGeneration) {
            _ = try await stack.workflow.inspect(context, expected: before.configurationID)
        }
        try await stack.store.close()
        let reopened = try await open(f)
        let restored = try await reopened.inspect()
        XCTAssertFalse(restored.requiresEditWarning(for: active))
        XCTAssertTrue(restored.requiresEditWarning(for: other))
        XCTAssertEqual(restored.inventory.selection.selected, active)
        XCTAssertFalse(String(reflecting: restored).contains("private-"))
    }

    func testValidActiveEditUsesNewGenerationAndSuppressesOnlyConfirmedContent() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("original"), in: f.context(), activate: true)
        let prior = try await stack.inspect()
        let context = f.context()
        let next = f.context(pairing: 2, operation: context.operation.operationID)
        let input = try f.input(f.bytes("edited"), in: f.context(pairing: 2, identity: context.operation))
        let request = try f.warning(context)
        let edit = PairingMaintenanceEdit(original: active, input: input, context: context, activation: next, warning: request)
        let result = try await stack.workflow.edit(edit, from: prior, decisions: f.decisions,
                                                  warningApproval: f.approval(prior.configurationID, generations: next.generations))
        guard case .saved(let saved, let warning) = result else { return XCTFail("Expected confirmed edit") }
        let change = try XCTUnwrap(try warning.get())
        XCTAssertEqual(change.savedSnapshot.revision.rawValue, prior.configurationID.revision.rawValue + 1)
        XCTAssertEqual(saved.status, .authenticated)
        XCTAssertEqual(saved.generations, next.generations)
        XCTAssertEqual(saved.identity.contentDigest, input.claimedDigest)
        XCTAssertNotEqual(saved.identity, active.identity)
        let after = try await stack.inspect(pairing: 2)
        XCTAssertEqual(after.inventory.selection.selected, saved)
        XCTAssertEqual(Set(after.inventory.records), [active, saved])
        XCTAssertFalse(after.requiresEditWarning(for: saved))
        XCTAssertTrue(after.requiresEditWarning(for: active))
        let original = try await stack.repository.reconcile(context.operation)
        let selected = try await stack.repository.reconcile(next.operation)
        XCTAssertEqual(original.intent.deviceLifecycle?.kind, .stagePairing)
        XCTAssertEqual(selected.intent.deviceLifecycle?.activatedPairing, saved.identity)
        XCTAssertEqual(f.keychain.count, 2)
        try await stack.store.close()
        let reopened = try await open(f, pairing: 2)
        let durable = try await reopened.inspect(pairing: 2)
        XCTAssertEqual(durable.inventory.selection.selected, saved)
        XCTAssertFalse(durable.requiresEditWarning(for: saved))
    }

    func testInvalidEditAndWrongDecisionPreserveLastUsableRecord() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("original"), in: f.context(), activate: true)
        let before = try await stack.inspect()
        let operation = f.context()
        let next = f.context(pairing: 2, operation: operation.operation.operationID)
        let edit = PairingMaintenanceEdit(original: active,
            input: try f.input(Data("private-malformed-0013".utf8), in: f.context(pairing: 2, identity: operation.operation)),
            context: operation, activation: next, warning: try f.warning(operation))
        let approval = try f.approval(before.configurationID, generations: next.generations)
        await f.decisions.respond(.reject)
        await failure(.userRejected, operation: operation.operation) {
            _ = try await stack.workflow.edit(edit, from: before, decisions: f.decisions, warningApproval: approval)
        }
        XCTAssertFalse(f.source.used(edit.input.input))
        await f.decisions.respond(.approve, foreign: true)
        await failure(.staleGeneration, operation: operation.operation) {
            _ = try await stack.workflow.edit(edit, from: before, decisions: f.decisions, warningApproval: approval)
        }
        XCTAssertFalse(f.source.used(edit.input.input))
        await f.decisions.respond(.approve)
        await failure(.invalidInput, operation: operation.operation) {
            _ = try await stack.workflow.edit(edit, from: before, decisions: f.decisions, warningApproval: approval)
        }
        let after = try await stack.inspect()
        XCTAssertEqual(after.inventory, before.inventory)
        XCTAssertEqual(after.configurationID, before.configurationID)
        XCTAssertTrue(after.requiresEditWarning(for: active))
        XCTAssertEqual(f.keychain.count, 1)
    }

    func testSuccessfulInactiveEditAndRejectedSuppressionPreserveActiveRecord() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("active"), in: f.context(), activate: true)
        let inactive = try await stack.seed(f.bytes("inactive"), in: f.context())
        let initial = try await stack.inspect()
        let ctx = f.context()
        let suppression = try await stack.workflow.suppressWarning(for: inactive, in: ctx, expected: initial.configurationID,
            approval: f.approval(initial.configurationID, generations: ctx.generations))
        let committed = try XCTUnwrap(suppression)
        let before = try await stack.inspect()
        let input = try f.input(f.bytes("inactive-edit"), in: ctx)
        let edit = PairingMaintenanceEdit(original: inactive, input: input, context: ctx)
        let result = try await stack.workflow.edit(edit, from: before, decisions: f.decisions,
            warningApproval: f.approval(committed.savedSnapshot.id, generations: ctx.generations, answer: .reject))
        guard case .saved(let saved, .failure(let rejection)) = result else {
            return XCTFail("Expected durable edit and independent rejected warning change")
        }
        XCTAssertEqual(rejection.code, .userRejected)
        XCTAssertEqual(saved.status, .unverified)
        let after = try await stack.inspect()
        XCTAssertEqual(after.inventory.selection.selected, active)
        XCTAssertEqual(after.configurationID, committed.savedSnapshot.id)
        XCTAssertEqual(Set(after.inventory.records), [active, inactive, saved])
        XCTAssertTrue(after.requiresEditWarning(for: saved))
        let decisions = await f.decisions.count
        XCTAssertEqual(decisions, 0)
    }

    func testFailedActivationRetainsStagedRecordAndLastGoodSelection() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("original"), in: f.context(), activate: true)
        let before = try await stack.inspect()
        let context = f.context()
        let next = f.context(pairing: 2, operation: context.operation.operationID)
        let input = try f.input(f.bytes("edited"), in: f.context(pairing: 2, identity: context.operation))
        let edit = PairingMaintenanceEdit(original: active, input: input, context: context, activation: next,
                                           warning: try f.warning(context))
        await f.authority.failNextDrain()
        let result = try await stack.workflow.edit(edit, from: before, decisions: f.decisions,
            warningApproval: f.approval(before.configurationID, generations: next.generations))
        guard case .staged(let saved, let error) = result else { return XCTFail("Expected retained unverified candidate") }
        XCTAssertEqual(error.code, .unavailable)
        XCTAssertEqual(error.attemptID, next.operation.attemptID)
        XCTAssertEqual(saved.status, .unverified)
        let after = try await stack.inspect()
        XCTAssertEqual(after.inventory.selection.selected, active)
        XCTAssertEqual(Set(after.inventory.records), [active, saved])
        XCTAssertEqual(after.configurationID, before.configurationID)
        XCTAssertEqual(f.keychain.count, 2)
    }

    func testProtectedExportRequiresExplicitConsentAndRevalidatesAfterReadback() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let record = try await stack.seed(f.bytes("export"), in: f.context(), activate: true)
        let current = try await stack.inspect()
        let context = f.context()
        let handoff = UUID()
        await failure(.userRejected) {
            _ = try await stack.workflow.export(record, from: current.inventory, protection: f.protection(consent: false),
                                                handoffID: handoff, context: context)
        }
        await failure(.invalidInput) {
            _ = try await stack.workflow.export(record, from: current.inventory, protection: f.protection(mode: .sanitized),
                                                handoffID: handoff, context: context)
        }
        let before = await f.transport.issued
        XCTAssertEqual(before, 0)

        let policy = f.protection()
        let lease = try await stack.workflow.export(record, from: current.inventory, protection: policy,
                                                    handoffID: handoff, context: context)
        XCTAssertEqual(lease.recipientID, policy.recipientID)
        XCTAssertEqual(lease.handoffID, handoff)
        XCTAssertFalse(String(reflecting: lease).contains(record.credential.id.uuidString))

        // When the second read follows issuance, the lease expires while the operation stays live.
        await f.transport.expireOnReadback()
        await failure(.deadlineExceeded) {
            _ = try await stack.workflow.export(record, from: current.inventory, protection: policy,
                                                handoffID: UUID(), context: f.context())
        }
        let revoked = await f.transport.revoked
        XCTAssertEqual(revoked.count, 1)
        XCTAssertNotEqual(revoked.first?.id, lease.id)
    }

    func testCancellationAfterExportIssuanceRevokesOnlyOwnedLease() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let record = try await stack.seed(f.bytes("export"), in: f.context())
        let current = try await stack.inspect()
        let context = f.context()
        let handoff = UUID()
        await f.transport.cancelOnReadback()
        await failure(.cancelled, operation: context.operation) {
            let task = Task {
                try await stack.workflow.export(record, from: current.inventory, protection: f.protection(),
                                                handoffID: handoff, context: context)
            }
            _ = try await task.value
        }
        let revoked = await f.transport.revoked
        XCTAssertEqual(revoked.map(\.handoffID), [handoff])
        XCTAssertEqual(revoked.first?.scope, f.scope)
        let after = try await stack.inspect()
        XCTAssertEqual(after.inventory, current.inventory)
    }

    func testRemoveAndResetRetireExactRecordsKeepOtherDeviceAndNeverDeleteVault() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("selected"), in: f.context(), activate: true)
        let inactive = try await stack.seed(f.bytes("inactive"), in: f.context())
        let foreign = try Scope(installationID: f.scope.installationID, deviceID: .init(rawValue: UUID()))
        let retained = try await stack.seed(f.bytes("other-device"), in: f.context(scope: foreign))
        let before = try await stack.inspect()
        let removal = try f.removal(inactive)
        let retired = try await stack.workflow.remove(removal, from: before.inventory, inspectionContext: f.context())
        XCTAssertEqual(retired.operation, removal.context.operation)
        XCTAssertEqual(retired.authorizationID, removal.authorization.id)
        XCTAssertEqual(retired.remaining.selection.selected, active)
        XCTAssertEqual(retired.remaining.records, [active])
        XCTAssertFalse(retired.remaining.isPairingReset)
        let reset = try f.removal(active)
        let result = try await stack.workflow.reset([reset], from: retired.remaining, inspectionContext: f.context())
        guard case .completed(let receipts) = result else { return XCTFail("Expected exact confirmed reset") }
        XCTAssertEqual(receipts.map(\.record), [active.identity])
        let after = try await stack.inspect()
        XCTAssertTrue(after.inventory.isPairingReset)
        XCTAssertTrue(after.inventory.records.isEmpty)
        XCTAssertNil(after.inventory.selection.selected)
        XCTAssertEqual(after.configurationID, before.configurationID)
        let untouched = try await stack.inventory(f.context(scope: foreign))
        XCTAssertEqual(untouched.records, [retained])
        XCTAssertEqual(f.keychain.count, 3)
        XCTAssertEqual(f.keychain.deletionCount, 0)
        try await stack.store.close()
        let reopened = try await open(f)
        let restored = try await reopened.inspect()
        XCTAssertTrue(restored.inventory.isPairingReset)
        let proof = try await reopened.repository.reconcile(reset.context.operation)
        XCTAssertEqual(proof.intent.deviceLifecycle?.retirement?.authorizationID, reset.authorization.id)
    }

    func testPartialResetRetainsOriginalAttemptAndReconcilesWithoutReplay() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let active = try await stack.seed(f.bytes("selected"), in: f.context(), activate: true)
        let inactive = try await stack.seed(f.bytes("inactive"), in: f.context())
        let before = try await stack.inspect()
        let first = try f.removal(inactive)
        let last = try f.removal(active)
        await failure(.staleGeneration) {
            _ = try await stack.workflow.reset([first, first], from: before.inventory, inspectionContext: f.context())
        }
        let afterRejected = try await stack.inspect()
        XCTAssertEqual(afterRejected.inventory, before.inventory)
        await f.authority.onRetirement(of: active.identity) {
            await stack.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        }
        let result = try await stack.workflow.reset([first, last], from: before.inventory, inspectionContext: f.context())
        guard case .interrupted(let receipts, let unknown) = result else { return XCTFail("Expected original partial reset") }
        XCTAssertEqual(receipts.map(\.record), [inactive.identity])
        XCTAssertEqual(unknown.code, .unknownOutcome)
        XCTAssertEqual(unknown.operationID, last.context.operation.operationID)
        XCTAssertEqual(unknown.attemptID, last.context.operation.attemptID)
        XCTAssertEqual(unknown.recoveryAction, .reconcileEffect)
        await failure(.unavailable) { _ = try await stack.inspect() }
        try await stack.store.close()
        let reopened = try await open(f)
        let reconciled = try await reopened.repository.reconcile(last.context.operation)
        XCTAssertNotNil(reconciled.ownerCommit)
        XCTAssertEqual(reconciled.intent.deviceLifecycle?.retirement?.key, active.identity)
        let after = try await reopened.inspect()
        XCTAssertTrue(after.inventory.records.isEmpty)
        XCTAssertEqual(f.keychain.deletionCount, 0)
        let retirements = await f.authority.retirements
        XCTAssertEqual(retirements, [inactive.identity, active.identity])
    }

    func testRetirementReplyFromDifferentWriterRevisionRequiresReconciliation() async throws {
        let f = try fixture()
        let stack = try await open(f, staleRetirementReadback: true)
        let record = try await stack.seed(f.bytes("retire"), in: f.context())
        let before = try await stack.inspect()
        let removal = try f.removal(record)
        await failure(.unknownOutcome, operation: removal.context.operation) {
            _ = try await stack.workflow.remove(removal, from: before.inventory, inspectionContext: f.context())
        }
        let reconciled = try await stack.repository.reconcile(removal.context.operation)
        XCTAssertEqual(reconciled.intent.deviceLifecycle?.retirement?.key, record.identity)
        let after = try await stack.inspect()
        XCTAssertGreaterThan(after.inventory.storeRevision.value, before.inventory.storeRevision.value)
        XCTAssertTrue(after.inventory.isPairingReset)
    }

    func testWrongScopeStaleRevisionAndExpirationDoNotReachRetirement() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let record = try await stack.seed(f.bytes("original"), in: f.context())
        let before = try await stack.inspect()
        let ctx = f.context()
        let foreign = try Scope(installationID: f.scope.installationID, deviceID: .init(rawValue: UUID()))
        await failure(.staleGeneration) {
            _ = try await stack.workflow.remove(f.removal(record, in: f.context(scope: foreign)), from: before.inventory,
                                                 inspectionContext: ctx)
        }
        await failure(.invalidInput) {
            _ = try await stack.workflow.remove(f.removal(record, revision: record.revision + 1), from: before.inventory,
                                                 inspectionContext: ctx)
        }
        let expired = try f.removal(record, cutoff: 2)
        f.clock.move(2)
        await failure(.deadlineExceeded) {
            _ = try await stack.workflow.remove(expired, from: before.inventory, inspectionContext: ctx)
        }
        let retirements = await f.authority.retirements
        XCTAssertTrue(retirements.isEmpty)
        let after = try await stack.inspect()
        XCTAssertEqual(after.inventory, before.inventory)
        XCTAssertEqual(f.keychain.count, 1)
    }

    private func fixture() throws -> MaintenanceFixture {
        let value = try MaintenanceFixture()
        addTeardownBlock { try FileManager.default.removeItem(at: value.root) }
        return value
    }

    private func open(_ fixture: MaintenanceFixture, pairing: UInt64 = 1, staleRetirementReadback: Bool = false)
        async throws -> MaintenanceStack {
        let stack = try await fixture.open(pairing: pairing, staleRetirementReadback: staleRetirementReadback)
        addTeardownBlock { try await stack.store.close() }
        return stack
    }

    private func failure(_ expected: FailureCode, operation: OperationIdentity? = nil,
                         file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch let error as Failure {
            XCTAssertEqual(error.code, expected, file: file, line: line)
            if let operation {
                XCTAssertEqual(error.operationID, operation.operationID, file: file, line: line)
                XCTAssertEqual(error.attemptID, operation.attemptID, file: file, line: line)
            }
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains("private-"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

private struct MaintenanceFixture: Sendable {
    let root: URL
    let scope: Scope
    let device: DeviceID
    let settings: SettingScope
    let schema: StoreSchema
    let authorityID = UUID()
    let clock = MaintenanceClock()
    let source = MaintenanceInput()
    let keychain = MaintenanceKeychain()
    let decisions = MaintenanceDecisions()
    let effects = MaintenanceEffects()
    let authority = MaintenanceAuthority()
    let transport: MaintenanceTransport
    let wall = MaintenanceWall()
    let controller: Curve25519.Signing.PrivateKey

    init() throws {
        let external = ProcessInfo.processInfo.environment["BYSTORE_PAIRING_MAINTENANCE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = external.appendingPathComponent("BSTDEV0013-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        device = DeviceID(rawValue: UUID())
        scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device)
        settings = try SettingScope(identity: scope)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.deviceLifecycleWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        transport = MaintenanceTransport(clock: clock)
        controller = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x13, count: 32))
    }

    func open(pairing: UInt64, staleRetirementReadback: Bool) async throws -> MaintenanceStack {
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw MaintenanceFixtureError.fixture }
        let access = PairingVaultInputAdmission(source: source, clock: clock)
        let vault = try ScopedVault(keychain: keychain, clock: clock, inputAccess: access)
        let repo = DeviceConnectivityRepository(store: store, schema: schema, installation: scope.installationID,
            vault: vault, authority: authority, authorityID: authorityID, clock: clock)
        _ = try await store.registerApplicationGenerationOwner(repo.applicationRegistration())
        let schema = try SettingSchema(descriptors: M10Settings.configurationDescriptors())
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope: context(pairing: pairing).generations], clock: clock)
        let configuration = try ConfigurationService(
            repository: ConfigurationRepository(store: store, schema: self.schema, settingSchema: schema,
                currentGenerations: { try await fence.currentGenerations(for: $0.identity) }, clock: clock, generationFence: fence),
            schema: schema, ownerPorts: [.init(owner: .deviceConnectivity, port: effects)], clock: wall
        )
        let devices = MaintenanceSelection(repository: repo, fence: fence)
        let selection = try PairingProtocolSelection(configuration: configuration, monotonic: clock, wall: wall, devices: devices)
        let importer = DevicePairingRecordImporter(repository: repo, vault: vault, inputs: access, clock: clock) { context in
            let current = try await repo.protocolSelection(context)
            return try PairingImportTarget(scope: context.scope, generations: context.generations,
                                          peer: peer(in: context.scope), selectionRevision: current.revision)
        }
        let submit = PairingFileImport(clock: clock) { input, device in try await importer.importRecord(input, expected: device) }
        let read: PairingInspectionEditAndRemoval.ReadOwner = { context in
            await transport.onInventoryRead()
            return try await Self.inventory(repo, context)
        }
        let core = try PairingInspectionEditAndRemoval(configuration: configuration, selection: selection, importer: submit,
            readOwner: read, retire: { removal, expected in
                let stored = try await repo.read(scope: removal.context.scope, generations: removal.context.generations)
                let receipt = try await repo.commit(.retire(removal.record.identity, removal.authorization),
                    context: removal.context, expected: stored.writeRevision, expectedSelectionRevision: expected.selection.revision)
                guard receipt.ownerCommit != nil, let proof = receipt.intent.deviceLifecycle?.retirement else {
                    throw MaintenanceFixtureError.fixture
                }
                let observed = try await Self.inventory(repo, DeviceRequestContext(operation: removal.context.operation,
                    scope: expected.selection.scope, generations: expected.selection.generations, deadline: removal.context.deadline))
                let remaining = staleRetirementReadback
                    ? try PairingMaintenanceInventory(selection: observed.selection, storeRevision: expected.storeRevision,
                        records: observed.records, isPairingReset: observed.isPairingReset)
                    : observed
                return PairingMaintenanceRetirement(record: proof.key, revision: proof.pairingRevision,
                    operation: receipt.intent.operation, authorizationID: proof.authorizationID, remaining: remaining)
            }, issueExport: { try await transport.issue($0, $1, $2, $3) },
            revokeExport: { await transport.revoke($0) }, clock: clock, wall: wall)
        return MaintenanceStack(fixture: self, store: store, repository: repo, configuration: configuration,
                                importer: submit, workflow: core, inventory: read)
    }

    static func inventory(_ repo: DeviceConnectivityRepository, _ context: DeviceRequestContext) async throws
        -> PairingMaintenanceInventory {
        let owner = try await repo.protocolSelection(context)
        let stored = try await repo.read(scope: owner.scope, generations: owner.generations)
        let records = stored.rows.compactMap(\.pairing)
        return try PairingMaintenanceInventory(selection: owner, storeRevision: stored.writeRevision,
                                                records: records, isPairingReset: records.isEmpty)
    }

    func context(pairing: UInt64 = 1, scope: Scope? = nil, operation: OperationID? = nil,
                 identity: OperationIdentity? = nil) -> DeviceRequestContext {
        .init(operation: identity ?? .init(operationID: operation ?? .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
              scope: scope ?? self.scope, generations: .init(device: .init(rawValue: 1), pairing: .init(rawValue: pairing)),
              deadline: .init(instant: .init(uptimeNanoseconds: 100)))
    }

    func bytes(_ value: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["identifier": "private-controller-0013",
            "private_key": controller.rawRepresentation, "public_key": controller.publicKey.rawRepresentation,
            "private-edit-fixture": value], format: .xml, options: 0)
    }

    func input(_ bytes: Data, in context: DeviceRequestContext) throws -> PairingInput {
        let device = try XCTUnwrap(context.scope.deviceID)
        let handle = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .pairing,
            purpose: .pairingCredential, operation: context.operation, scope: context.scope,
            generations: context.generations, deadline: context.deadline)
        source.insert(bytes, for: handle)
        return try PairingInput(input: handle, expectedPeer: device, protocolKind: .remotePairing, formatVersion: 1,
            claimedDigest: .init(digest: SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))), context: context)
    }

    func peer(in scope: Scope) throws -> PairingPeerBinding {
        let id = try XCTUnwrap(scope.deviceID)
        return try PairingPeerBinding(deviceID: id, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-peer-\(id.rawValue.uuidString)"),
            publicKeyFingerprint: .init(digest: SHA256Digest(bytes: Data(repeating: 0x42, count: 32))))
    }

    func warning(_ context: DeviceRequestContext) throws -> DecisionRequest {
        try DecisionRequest(id: .init(rawValue: UUID()), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations, deadline: context.deadline,
            choices: [.approve, .reject])
    }

    func approval(_ snapshot: ConfigSnapshotID, generations: ContextGenerations, answer: DecisionChoice = .approve)
        throws -> PairingWarningApproval {
        let frozen = try FrozenContext(operationID: .init(rawValue: UUID()), scope: scope,
            configurationRevision: snapshot.revision, generations: generations,
            deadline: .init(instant: wall.now().addingTimeInterval(30)), interactionPolicy: .foreground)
        return PairingWarningApproval(context: frozen) { plan in
            let request = try DecisionRequest(id: .init(rawValue: UUID()), operationID: frozen.operationID,
                attemptID: .init(rawValue: UUID()), generations: frozen.generations,
                deadline: .init(instant: .init(uptimeNanoseconds: 100)), choices: [.approve, .reject])
            let validation = DecisionValidationContext(operationID: frozen.operationID, attemptID: request.attemptID,
                                                       generations: frozen.generations)
            let decision = DecisionAnswer(requestID: request.id, operationID: request.operationID,
                attemptID: request.attemptID, generations: request.generations, choice: answer)
            return try ConfigurationChangeAuthorization(plan: plan, request: request, answer: decision,
                validationContext: validation, at: clock.now(), expiresAt: wall.now().addingTimeInterval(20))
        }
    }

    func protection(consent: Bool = true, mode: ExportProtection.Mode = .encrypted) -> ExportProtection {
        .init(owner: .pairing, purpose: .pairingExport, recipientID: UUID(), destination: .documentPicker,
              format: .pairingRecord, mode: mode, explicitConsent: consent, requiresPassphrase: false, passphrase: nil)
    }

    func removal(_ record: PairingRecordRef, in selected: DeviceRequestContext? = nil,
                 revision: UInt64? = nil, cutoff: UInt64 = 90) throws -> PairingMaintenanceRemoval {
        let ctx = selected ?? context(pairing: record.generations.pairing?.rawValue ?? 1)
        let authorization = try DeleteAuthorization(id: UUID(), target: .pairing(record.identity, expectedRevision: revision ?? record.revision),
            owner: .pairing, operation: ctx.operation, scope: ctx.scope, generations: ctx.generations,
            deadline: .init(instant: .init(uptimeNanoseconds: cutoff)))
        return PairingMaintenanceRemoval(record: record, context: ctx, authorization: authorization)
    }
}

private struct MaintenanceStack: Sendable {
    let fixture: MaintenanceFixture
    let store: PrivateStore
    let repository: DeviceConnectivityRepository
    let configuration: ConfigurationService
    let importer: PairingFileImport
    let workflow: PairingInspectionEditAndRemoval
    let inventory: PairingInspectionEditAndRemoval.ReadOwner

    func seed(_ data: Data, in context: DeviceRequestContext, activate: Bool = false) async throws -> PairingRecordRef {
        let input = try fixture.input(data, in: context)
        let candidate = try await importer.run(input, expectedDevice: input.expectedPeer)
        guard activate else { return candidate }
        let current = try await repository.protocolSelection(context)
        let result = try await repository.activateProtocol(candidate, context: fixture.context(scope: context.scope),
                                                           expectedSelectionRevision: current.revision)
        return try XCTUnwrap(result.selected)
    }

    func inspect(pairing: UInt64 = 1) async throws -> PairingMaintenanceInspection {
        let snapshot = try await configuration.snapshot(fixture.settings)
        return try await workflow.inspect(fixture.context(pairing: pairing), expected: snapshot.id)
    }
}

private struct MaintenanceSelection: PairingProtocolOwnerPort {
    let repository: DeviceConnectivityRepository
    let fence: ConfigurationGenerationFenceCoordinator

    func protocolSelection(_ context: DeviceRequestContext) async throws -> PairingProtocolOwnerView {
        try await repository.protocolSelection(context)
    }

    func activateProtocol(_ record: PairingRecordRef, context: DeviceRequestContext,
                          expectedSelectionRevision: UInt64) async throws -> PairingProtocolOwnerView {
        let view = try await repository.activateProtocol(record, context: context, expectedSelectionRevision: expectedSelectionRevision)
        try await fence.replace(view.generations, for: view.scope)
        return view
    }
}

private enum MaintenanceFixtureError: Error { case fixture }

private struct MaintenanceWall: ConfigurationWorkflowClock {
    func now() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }
}

private final class MaintenanceClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
    func move(_ time: UInt64) { lock.withLock { value = time } }
}

private actor MaintenanceDecisions: DecisionPort {
    private var choice: DecisionChoice = .approve
    private var foreign = false
    private(set) var count = 0

    func respond(_ choice: DecisionChoice, foreign: Bool = false) {
        self.choice = choice
        self.foreign = foreign
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        count += 1
        return DecisionAnswer(requestID: request.id, operationID: request.operationID,
            attemptID: foreign ? .init(rawValue: UUID()) : request.attemptID, generations: request.generations, choice: choice)
    }
}

private actor MaintenanceEffects: ConfigurationOwnerTransitionPort {
    private(set) var events: [String] = []
    private(set) var plans: [ConfigurationOwnerChangeRequest] = []
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        events.append("drain")
        plans.append(request)
    }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { events.append("apply") }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { events.append("restart") }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        events.append("reprobe")
        throw MaintenanceFixtureError.fixture
    }
}

private actor MaintenanceAuthority: DeviceRepositoryAuthority {
    private var failDrain = false
    private var faultTarget: PairingRecordIdentity?
    private var fault: (@Sendable () async -> Void)?
    private(set) var retirements: [PairingRecordIdentity] = []

    func failNextDrain() { failDrain = true }
    func onRetirement(of record: PairingRecordIdentity, trigger: @escaping @Sendable () async -> Void) {
        faultTarget = record
        fault = trigger
    }
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        try DeviceIdentitySnapshot(peer: record.peer, model: nil, productType: nil, operatingSystemBuild: "fixture-0013",
                                   evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {
        if failDrain {
            failDrain = false
            throw NSError(domain: "private-cleanup-sentinel-0013", code: 4)
        }
    }
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {
        retirements.append(record.identity)
        if faultTarget == record.identity { await fault?() }
    }
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {
        throw MaintenanceFixtureError.fixture
    }
}

private actor MaintenanceTransport {
    private enum NextRead { case expire, cancel }
    private let clock: MaintenanceClock
    private var planned: NextRead?
    private var afterIssue: NextRead?
    private(set) var issued = 0
    private(set) var revoked: [ExportLease] = []

    init(clock: MaintenanceClock) { self.clock = clock }
    func expireOnReadback() { planned = .expire }
    func cancelOnReadback() { planned = .cancel }
    func issue(_ record: PairingRecordRef, _ policy: ExportProtection, _ handoff: UUID, _ context: DeviceRequestContext)
        throws -> PairingMaintenanceExport {
        let lease = try ExportLease(id: UUID(), stagedOutputID: UUID(), rootID: UUID(), handoffID: handoff, owner: .pairing,
            protection: policy, operation: context.operation, scope: context.scope, generations: context.generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 50)), issuedAt: clock.now())
        issued += 1
        afterIssue = planned
        planned = nil
        return .init(record: record, lease: lease)
    }
    func revoke(_ lease: ExportLease) { revoked.append(lease) }
    func onInventoryRead() {
        let next = afterIssue
        afterIssue = nil
        switch next {
        case .expire: clock.move(50)
        case .cancel: withUnsafeCurrentTask { $0?.cancel() }
        case nil: break
        }
    }
}

private final class MaintenanceInput: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [SecretInput: Data] = [:]
    private var consumed = Set<UUID>()

    func insert(_ bytes: Data, for input: SecretInput) { lock.withLock { pending[input] = bytes } }
    func used(_ input: SecretInput) -> Bool { lock.withLock { consumed.contains(input.id) } }
    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        let data = try lock.withLock {
            guard let data = pending.removeValue(forKey: input) else { throw MaintenanceFixtureError.fixture }
            consumed.insert(input.id)
            return data
        }
        try data.withUnsafeBytes { try body($0, VaultInputBinding(issuer: input.issuer, namespace: nil)) }
    }
}

private final class MaintenanceKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "byStore.synthetic-pairing-0013")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var deletionRequests = 0
    var count: Int { lock.withLock { records.count } }
    var deletionCount: Int { lock.withLock { deletionRequests } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            records[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            return .status(errSecSuccess)
        }
    }
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard let record = records[account] else { return .failure(errSecItemNotFound) }
            return .success(.init(metadata: record.metadata, secret: includeSecret ? record.secret : nil, attributes: record.attributes))
        }
    }
    func delete(account: String) -> OSStatus {
        lock.withLock {
            deletionRequests += 1
            return errSecAuthFailed
        }
    }
    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            let accounts = records.keys.sorted().filter { account in afterAccount.map { account > $0 } ?? true }
            let items = accounts.prefix(limit).compactMap { records[$0] }.map {
                ScopedVaultKeychainInventoryItem(metadata: $0.metadata, attributes: $0.attributes)
            }
            return .page(items: items, revision: UInt64(records.count + 1),
                         nextAccount: accounts.count > limit ? accounts[limit - 1] : nil)
        }
    }
}
