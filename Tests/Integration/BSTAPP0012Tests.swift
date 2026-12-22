import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStore
#if os(iOS)
import UIKit
@_spi(PrivateStore) @testable import ByStoreInfrastructure
#endif

@MainActor
final class BSTAPP0012Tests: XCTestCase {
    func testCanonicalTintAndResetUseAuthorizedM02CommitAndOwnerReadback() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        XCTAssertNil(initial.tint)
        let tint = try M01ThemeHex("  #a1B2c3D4  ")
        let applied = try await fixture.save(tint, expected: initial.snapshotID)
        XCTAssertEqual(applied.status, .active)
        XCTAssertEqual(applied.ownerOutcomes.map(\.owner), [.application])
        XCTAssertEqual(applied.ownerOutcomes.first?.lastCompletedStep, .reprobe)
        XCTAssertEqual(fixture.projection.current?.tint?.value, "A1B2C3D4")
        XCTAssertEqual(fixture.projection.current?.snapshotID, applied.savedSnapshot.id)
        let proposed = await fixture.store.readPreview()
        XCTAssertEqual(proposed?.validation.effects, [.applyLive])
        XCTAssertEqual(proposed?.validation.transitions, [.reprobe])
        XCTAssertEqual(proposed?.validation.context.scope, fixture.scope.identity)

        let reset = try await fixture.save(nil, expected: applied.savedSnapshot.id)
        XCTAssertEqual(reset.status, .active)
        XCTAssertNil(fixture.projection.current?.tint)
        XCTAssertNil(reset.savedSnapshot.setting(try SettingID("SET-100")))
        XCTAssertEqual(reset.savedSnapshot.revision, try applied.savedSnapshot.revision.successor())
        XCTAssertEqual(reset.savedSnapshot.applicationLaunchState, applied.savedSnapshot.applicationLaunchState)
        XCTAssertEqual(reset.savedSnapshot.compatibilityEntries, applied.savedSnapshot.compatibilityEntries)
        XCTAssertEqual(reset.savedSnapshot.settings, fixture.initial.settings)
        XCTAssertFalse(reset.savedSnapshot.settings.contains { $0.identity.id.rawValue == "SET-138" })
    }

    func testUntrustedTintAndCrossInstallationSnapshotsCannotReplaceLastGood() async throws {
        let fixture = try ThemeFixture()
        let before = try await fixture.configuration.reload()
        for value in ["", "#1122GG", "#AABBCC0", "ＡABBCC", String(repeating: "a", count: 5000)] {
            XCTAssertThrowsError(try M01ThemeHex(value))
        }
        let foreign = try SettingScope(installationID: fixture.ids.installation(2))
        let snapshot = try ConfigSnapshot(id: ConfigSnapshotID(scope: foreign.identity, schemaVersion: 1,
                                                  revision: before.snapshotID.revision), scope: foreign, settings: [])
        XCTAssertThrowsError(try fixture.projection.observe(snapshot, in: foreign)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertEqual(fixture.projection.current, before)
        let counts = await fixture.store.counts()
        XCTAssertEqual(counts, [0, 0])
    }

    func testDeclinedForeignAndExpiredDecisionsNeverCommit() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        let tint = try M01ThemeHex("A1B2C3")
        await expect(.userRejected) {
            try await fixture.configuration.save(tint, expected: initial.snapshotID, isCurrent: { true }) {
                ThemeFixture.answer($0, choice: .reject)
            }
        }
        await expect(.userRejected) {
            try await fixture.configuration.save(tint, expected: initial.snapshotID, isCurrent: { true }) {
                DecisionAnswer(requestID: $0.id, operationID: fixture.ids.operation(999), attemptID: $0.attemptID,
                               generations: $0.generations, choice: .approve)
            }
        }
        await expect(.deadlineExceeded) {
            try await fixture.configuration.save(tint, expected: initial.snapshotID, isCurrent: { true }) {
                fixture.clock.set($0.deadline.instant)
                return ThemeFixture.answer($0)
            }
        }
        let counts = await fixture.store.counts()
        XCTAssertEqual(counts, [3, 0])
        XCTAssertEqual(fixture.projection.current, initial)
    }

    func testStaleSceneAndRepositoryRevisionFenceThemeCommit() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        let tint = try M01ThemeHex("A1B2C3")
        var current = true
        await expect(.staleGeneration) {
            try await fixture.configuration.save(tint, expected: initial.snapshotID, isCurrent: { current }) {
                current = false
                return ThemeFixture.answer($0)
            }
        }
        _ = try await fixture.save(tint, expected: initial.snapshotID)
        await expect(.staleGeneration) { try await fixture.save(nil, expected: initial.snapshotID) }
        let counts = await fixture.store.counts()
        XCTAssertEqual(counts[1], 1)
        XCTAssertEqual(fixture.projection.current?.tint, tint)
    }

    func testCancelledConsentAndStorageFailureKeepLastGoodTint() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        let tint = try M01ThemeHex("A1B2C3")
        let gate = AppearanceTestGate()
        let task = Task {
            try await fixture.configuration.save(tint, expected: initial.snapshotID, isCurrent: { true }) {
                await gate.wait()
                return ThemeFixture.answer($0)
            }
        }
        await gate.arrival()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { try await task.value }
        await fixture.store.rejectCommit()
        await expect(.persistenceFailure) { try await fixture.save(tint, expected: initial.snapshotID) }
        let counts = await fixture.store.counts()
        XCTAssertEqual(counts, [2, 0])
        XCTAssertEqual(fixture.projection.current, initial)
    }

    func testSavedThemeAndOwnerReadbackAreDistinctAndRecoverWithARead() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        let tint = try M01ThemeHex("A1B2C3")
        await fixture.store.rejectNextReadAfterCommit()
        let result = try await fixture.save(tint, expected: initial.snapshotID)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .unknown)
        XCTAssertEqual(fixture.projection.current, initial)
        let readback = try await fixture.configuration.reload()
        XCTAssertEqual(readback.snapshotID, result.savedSnapshot.id)
        XCTAssertEqual(readback.tint, tint)
        let counts = await fixture.store.counts()
        XCTAssertEqual(counts, [1, 1])
        let last = try fixture.projection.observe(fixture.initial, in: fixture.scope)
        XCTAssertEqual(last, readback)
    }

    func testMismatchedCommitResponseCannotConfirmThatTheTintWasSaved() async throws {
        let fixture = try ThemeFixture()
        let initial = try await fixture.configuration.reload()
        let tint = try M01ThemeHex("A1B2C3")
        await fixture.store.returnPreviousSnapshotOnCommit()
        await expect(.unknownOutcome) { try await fixture.save(tint, expected: initial.snapshotID) }
        XCTAssertEqual(fixture.projection.current, initial)
        let readback = try await fixture.configuration.reload()
        XCTAssertEqual(readback.tint, tint)
        XCTAssertEqual(readback.snapshotID.revision, try initial.snapshotID.revision.successor())
    }

    func testMissingUnsupportedAndNoOpIconRequestsEmitNoNativeMutation() throws {
        let fixture = IconFixture()
        let missing = fixture.controller(registered: [])
        XCTAssertEqual(missing.choices, [.primary])
        XCTAssertThrowsError(try missing.select(.grayscale, isCurrent: { true }))
        fixture.supported = false
        let unsupported = fixture.controller()
        XCTAssertThrowsError(try unsupported.select(.grayscale, isCurrent: { true }))
        fixture.supported = true
        let available = fixture.controller()
        XCTAssertNil(try available.select(.primary, isCurrent: { true }))
        XCTAssertThrowsError(try available.select(.grayscale, isCurrent: { false })) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertTrue(fixture.calls.isEmpty)
    }

    func testScopeLossAndCancellationBeforeIconDispatchKeepOriginal() async throws {
        let fixture = IconFixture()
        let model = fixture.controller()
        let id = try XCTUnwrap(model.select(.grayscale, isCurrent: { true }))
        model.cancelBeforeDispatch(id)
        await waitUntil { !model.canReconcile && model.canChange }
        XCTAssertEqual(model.selected, .primary)
        XCTAssertTrue(fixture.calls.isEmpty)
        fixture.currentScene = true
        let stale = try XCTUnwrap(model.select(.grayscale, isCurrent: { fixture.currentScene }))
        fixture.currentScene = false
        await waitUntil {
            if case .failed(let failure) = model.outcome { return failure.operationID == stale }
            return false
        }
        XCTAssertTrue(fixture.calls.isEmpty)
        XCTAssertEqual(model.selected, .primary)
    }

    func testIconAcknowledgementNeedsExactSystemReadbackAndRelaunchReadsOS() async throws {
        let fixture = IconFixture()
        let model = fixture.controller()
        let id = try XCTUnwrap(model.select(.grayscale, isCurrent: { true }))
        XCTAssertEqual(model.selected, .primary)
        XCTAssertThrowsError(try model.select(.grayscale, isCurrent: { true }))
        await waitUntil { model.outcome == .confirmed(id) }
        XCTAssertEqual(fixture.calls, [.grayscale])
        XCTAssertEqual(model.selected, .grayscale)
        let reopened = fixture.controller()
        XCTAssertEqual(reopened.selected, .grayscale)
        let reset = try XCTUnwrap(reopened.select(.primary, isCurrent: { true }))
        await waitUntil { reopened.outcome == .confirmed(reset) }
        XCTAssertEqual(reopened.selected, .primary)
        XCTAssertEqual(fixture.calls, [.grayscale, .primary])
    }

    func testIconTimeoutFencesAnotherRequestUntilLateNativeReadback() async throws {
        let fixture = IconFixture()
        let native = AppearanceTestGate()
        let time = AppearanceTestGate()
        fixture.handoff = { await native.wait() }
        let model = fixture.controller(wait: { _ in await time.wait() })
        let id = try XCTUnwrap(model.select(.grayscale, isCurrent: { fixture.currentScene }))
        await native.arrival()
        await time.arrival()
        fixture.currentScene = false
        model.cancelBeforeDispatch(id)
        await time.release()
        await waitUntil {
            if case .needsReadback(let failure) = model.outcome {
                return failure.code == .deadlineExceeded && failure.operationID == id
            }
            return false
        }
        XCTAssertThrowsError(try model.reconcile(id))
        XCTAssertFalse(model.canChange)
        XCTAssertEqual(model.selected, .primary)
        await native.release()
        await waitUntil { model.outcome == .confirmed(id) }
        XCTAssertEqual(model.selected, .grayscale)
        XCTAssertEqual(fixture.calls, [.grayscale])
    }

    func testMismatchedIconCallbackReconcilesOriginalRequestWithoutReplay() async throws {
        let fixture = IconFixture()
        fixture.writeSelection = false
        let model = fixture.controller()
        let id = try XCTUnwrap(model.select(.grayscale, isCurrent: { true }))
        await waitUntil { model.canReconcile }
        XCTAssertEqual(model.selected, .primary)
        XCTAssertThrowsError(try model.select(.grayscale, isCurrent: { true }))
        XCTAssertThrowsError(try model.reconcile(fixture.ids.operation(999)))
        fixture.name = ByStoreIcon.grayscale.alternateName
        try model.reconcile(id)
        XCTAssertEqual(model.outcome, .confirmed(id))
        XCTAssertEqual(model.selected, .grayscale)
        XCTAssertEqual(fixture.calls, [.grayscale])
    }

    func testIconFailureIsRedactedAndDoesNotInventASelection() async throws {
        let fixture = IconFixture()
        fixture.error = NSError(domain: "PRIVATE-NATIVE-IDENTIFIER", code: 91,
                                userInfo: [NSLocalizedDescriptionKey: "PRIVATE-DIAGNOSTIC"])
        let model = fixture.controller()
        let id = try XCTUnwrap(model.select(.grayscale, isCurrent: { true }))
        await waitUntil {
            if case .failed(let failure) = model.outcome {
                XCTAssertEqual(failure.code, .backendFailure)
                XCTAssertEqual(failure.operationID, id)
                XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-"))
                return true
            }
            return false
        }
        XCTAssertEqual(model.selected, .primary)
        fixture.name = "PRIVATE-STALE-ICON"
        let reopened = fixture.controller()
        XCTAssertNil(reopened.selected)
        XCTAssertFalse(reopened.canChange)
    }

    #if os(iOS)
    func testAppHostedCatalogHasOriginalGrayscaleAndCanonicalPrimaryTint() throws {
        let active = AppearanceIconPort.application()
        XCTAssertEqual(active.bundledAlternates, ["AppIconGrayscale"])
        XCTAssertNotNil(UIColor(named: M01Settings.defaultThemeAssetName))
        XCTAssertEqual(UIColor(named: M01Settings.defaultThemeAssetName), UIColor(named: "AccentColor"))
        XCTAssertNotNil(AppearanceIconPort.preview(.grayscale))
        XCTAssertNotNil(AppearanceIconPort.preview(.primary))
        let authority = AppearanceIconController(port: active)
        XCTAssertEqual(authority.selected, ByStoreIcon(systemName: UIApplication.shared.alternateIconName))
    }

    func testAppHostedThemeReopensPrivateStoreAndRestoresAbsenceOnReset() async throws {
        let ids = DeterministicTestIdentifiers(namespace: 112)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTAPP0012-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = try SettingScope(installationID: ids.installation())
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: ids.request().rawValue),
                                     version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        let settingSchema = try SettingSchema(descriptors: M01Settings.configurationDescriptors())
        let clock = AppearanceTestClock()
        func open() throws -> (PrivateStore, AppearanceThemeConfiguration) {
            let store = PrivateStore(rootURL: root, installationID: ids.installation(), clock: clock, writerAuthorized: true)
            let repository = ConfigurationRepository(store: store, schema: schema, settingSchema: settingSchema,
                currentGenerations: ContextGenerations(), clock: clock,
                generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()],
                                                                          clock: clock))
            let workflow = try AppearanceThemeConfiguration(scope: scope, repository: repository,
                schema: settingSchema, projection: AppearanceThemeProjection(), clock: clock)
            return (store, workflow)
        }
        let (firstStore, first) = try open()
        let initial = try await first.reload()
        let tint = try M01ThemeHex("#20304080")
        let saved = try await first.save(tint, expected: initial.snapshotID, isCurrent: { true }) { ThemeFixture.answer($0) }
        XCTAssertEqual(saved.status, .active)
        try await firstStore.close()
        let (secondStore, second) = try open()
        let restored = try await second.reload()
        XCTAssertEqual(restored.tint, tint)
        XCTAssertEqual(restored.snapshotID, saved.savedSnapshot.id)
        let reset = try await second.save(nil, expected: restored.snapshotID, isCurrent: { true }) { ThemeFixture.answer($0) }
        XCTAssertEqual(reset.status, .active)
        try await secondStore.close()
        let (thirdStore, third) = try open()
        let final = try await third.reload()
        XCTAssertNil(final.tint)
        XCTAssertEqual(final.snapshotID, reset.savedSnapshot.id)
        try await thirdStore.close()
    }
    #endif

    private func expect<T>(_ code: FailureCode, _ work: () async throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        }
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("The owner did not publish the expected state", file: file, line: line)
    }
}

@MainActor
private struct ThemeFixture {
    let ids = DeterministicTestIdentifiers(namespace: 112)
    let projection = AppearanceThemeProjection()
    let clock = AppearanceTestClock()
    let scope: SettingScope
    let configuration: AppearanceThemeConfiguration
    let store: AppearanceFixtureStore
    let initial: ConfigSnapshot

    init() throws {
        scope = try SettingScope(installationID: ids.installation())
        let setting = SettingIdentity(id: try SettingID("SET-040"), scope: scope)
        initial = try ConfigSnapshot(id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1,
                                  revision: ConfigurationRevision(rawValue: 3)), scope: scope,
            settings: [ConfigurationSetting(identity: setting, value: SettingValue(boolean: false),
                                            businessOwner: .application)],
            applicationLaunchState: M01LaunchState(firstLaunch: nil, hasCompletedOnboarding: true))
        let descriptors = try M01Settings.configurationDescriptors()
        store = AppearanceFixtureStore(initial, descriptors: descriptors)
        configuration = try AppearanceThemeConfiguration(scope: scope, repository: store,
            schema: SettingSchema(descriptors: descriptors), projection: projection, clock: clock)
    }

    func save(_ tint: M01ThemeHex?, expected: ConfigSnapshotID) async throws -> ConfigurationPlanApplyResult {
        try await configuration.save(tint, expected: expected, isCurrent: { true }) { Self.answer($0) }
    }

    static func answer(_ request: DecisionRequest, choice: DecisionChoice = .approve) -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                       generations: request.generations, choice: choice)
    }
}

private actor AppearanceFixtureStore: ConfigurationPort {
    private var current: ConfigSnapshot
    private let definitions: [SettingID: SettingDefinition]
    private var previewed: ChangePlan?
    private var previews = 0
    private var committed = 0
    private var failCommit = false
    private var failReadAfterSave = false
    private var returnPreviousSnapshot = false

    init(_ initial: ConfigSnapshot, descriptors: [SettingDescriptor]) {
        current = initial
        definitions = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0.definition) })
    }

    func readPreview() -> ChangePlan? { previewed }
    func counts() -> [Int] { [previews, committed] }
    func rejectCommit() { failCommit = true }
    func rejectNextReadAfterCommit() { failReadAfterSave = true }
    func returnPreviousSnapshotOnCommit() { returnPreviousSnapshot = true }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard current.scope == scope else { throw Self.failure(.staleGeneration) }
        if failReadAfterSave, committed > 0 {
            failReadAfterSave = false
            throw Self.failure(.persistenceFailure)
        }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        previews += 1
        guard current.id == draft.baseSnapshotID else { throw Self.failure(.staleGeneration) }
        let validation = try draft.validate(against: current, definitions: definitions, expectedRevision: expectedRevision,
                                            currentGenerations: ContextGenerations(), at: Date())
        let plan = try ChangePlan(id: UUID(), validation: validation)
        previewed = plan
        return plan
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        if failCommit { throw Self.failure(.persistenceFailure) }
        try plan.validateForCommit(current: current, currentGenerations: ContextGenerations(), at: Date())
        let previous = current
        var settings = current.settings
        for change in plan.validation.changes {
            settings.removeAll { $0.identity == change.identity }
            if case .set(let value) = change.action {
                settings.append(ConfigurationSetting(identity: change.identity, value: value, businessOwner: .application))
            }
        }
        current = try ConfigSnapshot(id: plan.proposedSnapshotID, scope: current.scope, settings: settings,
            compatibilityEntries: current.compatibilityEntries, applicationLaunchState: current.applicationLaunchState,
            providerRegistry: current.providerRegistry)
        committed += 1
        return returnPreviousSnapshot ? previous : current
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw Self.failure(.unavailable)
    }

    private static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(domain: .configuration, code: code, phase: .committing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}

@MainActor
private final class IconFixture {
    let ids = DeterministicTestIdentifiers(namespace: 112)
    var supported = true
    var name: String?
    var currentScene = true
    var writeSelection = true
    var handoff: (() async -> Void)?
    var error: (any Error)?
    var calls: [ByStoreIcon] = []

    func controller(registered: [String] = ["AppIconGrayscale"],
                    wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) })
        -> AppearanceIconController {
        AppearanceIconController(port: AppearanceIconPort(bundledAlternates: registered,
            supportsChanges: { self.supported }, read: { self.name }, set: { selection in
                let choice = try XCTUnwrap(ByStoreIcon(systemName: selection.name))
                self.calls.append(choice)
                await self.handoff?()
                if let error = self.error { throw error }
                if self.writeSelection { self.name = selection.name }
            }), wait: wait)
    }
}

private final class AppearanceTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 50)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: MonotonicInstant) { lock.withLock { instant = value } }
}

private actor AppearanceTestGate {
    private var suspended: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            suspended = continuation
            observer?.resume()
            observer = nil
        }
    }

    func arrival() async {
        if suspended == nil { await withCheckedContinuation { observer = $0 } }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}
