import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStore

@MainActor
final class BSTAPP0027Tests: XCTestCase {
    func testOwnerDefaultsAndEveryAllocatedLoggingStepResolveThroughM18() async throws {
        let fixture = try SettingsFixture()
        await fixture.presentation.reload()

        let value = try XCTUnwrap(fixture.presentation.saved)
        let operations = value.rows.filter { $0.group == .operation }
        XCTAssertEqual(operations.count, 40)
        XCTAssertEqual(Set(operations.map(\.id)).count, 40)
        XCTAssertTrue(operations.allSatisfy { !$0.isOn && !$0.defaultValue })
        XCTAssertFalse(value.showsDeveloperOptions)
        XCTAssertFalse(value.operationsLoggingEnabled)
        XCTAssertEqual(value.rows.count, 47)
        XCTAssertTrue(value.rows.first { $0.id.rawValue == "SET-036" }?.isOn == true)
        XCTAssertTrue(value.rows.first { $0.id.rawValue == "SET-099" }?.isOn == false)
        XCTAssertEqual(fixture.schema.registry.resolve("Step_preflightChecks")?.id.rawValue, "SET-151")
        XCTAssertEqual(fixture.schema.registry.resolve("Step_preflightChecks")?.usedAlias, true)
        XCTAssertTrue(fixture.presentation.canEdit)
    }

    func testCompatibilityProjectionReportsOnlySafeMetadataForInertEntries() async throws {
        let fixture = try SettingsFixture()
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-011"), .notRead)
        await fixture.presentation.reload()
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-011"), .retained)
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-037"), .retained)
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-099"), .unused)
        let value = try XCTUnwrap(fixture.presentation.saved)
        XCTAssertEqual(value.otherCompatibilityCount, 1)
        XCTAssertEqual(Set(value.compatibility.map { $0.id.rawValue }), ["SET-011", "SET-037"])
        XCTAssertTrue(value.compatibility.contains { $0.id.rawValue == "SET-037" && !$0.isActive })
        XCTAssertFalse(value.rows.contains { $0.id.rawValue == "SET-011" || $0.id.rawValue == "SET-037" })
        XCTAssertFalse(String(reflecting: value).contains(SettingsFixture.privateSentinel))
        XCTAssertEqual(value.id, fixture.initial.id)
    }

    func testDeveloperOptionsGestureRequiresFreshReadbackAndConfirmedM02Write() async throws {
        let fixture = try SettingsFixture()
        let presentation = fixture.presentation
        let id = try SettingID(M18Settings.debugModeSettingID)
        await presentation.previewDeveloperOptionsGesture()
        XCTAssertNil(presentation.review)

        await presentation.reload()
        await presentation.previewDeveloperOptionsGesture()
        let enable = try XCTUnwrap(presentation.review)
        XCTAssertEqual(enable.changes.map(\.id), [id])
        XCTAssertEqual(enable.changes.map(\.after), [true])
        XCTAssertEqual(presentation.saved?.showsDeveloperOptions, false)
        let before = await fixture.store.read()
        XCTAssertEqual(before, fixture.initial)
        XCTAssertEqual(fixture.decisionCount, 0)

        await presentation.save(reviewID: enable.id)
        XCTAssertEqual(presentation.saved?.showsDeveloperOptions, true)
        let enabled = await fixture.store.read()
        XCTAssertEqual(enabled.setting(id)?.value.booleanValue, true)
        XCTAssertEqual(enabled.compatibilityEntries, fixture.initial.compatibilityEntries)
        XCTAssertEqual(enabled.applicationLaunchState, fixture.initial.applicationLaunchState)

        presentation.suspend()
        await presentation.previewDeveloperOptionsGesture()
        XCTAssertNil(presentation.review)
        await presentation.reload()
        await presentation.previewDeveloperOptionsGesture()
        let disable = try XCTUnwrap(presentation.review)
        XCTAssertEqual(disable.changes.map(\.after), [false])
        await presentation.save(reviewID: disable.id)
        XCTAssertEqual(presentation.saved?.showsDeveloperOptions, false)
        XCTAssertEqual(fixture.decisionCount, 2)
    }

    func testPreviewAndUserConsentSaveOnlyScopedM02Preferences() async throws {
        let fixture = try SettingsFixture()
        let operations = try SettingID(M18Settings.verboseOperationsLoggingSettingID)
        await fixture.presentation.reload()
        await fixture.presentation.preview(.set(operations, true))
        let review = try XCTUnwrap(fixture.presentation.review)
        XCTAssertEqual(review.changes.map(\.id), [operations])
        XCTAssertEqual(review.changes.map(\.after), [true])
        XCTAssertEqual(fixture.presentation.saved?.operationsLoggingEnabled, false)
        let before = await fixture.store.read()
        XCTAssertEqual(before, fixture.initial)

        await fixture.presentation.save(reviewID: review.id)
        let saved = await fixture.store.read()
        XCTAssertEqual(saved.setting(operations)?.value.booleanValue, true)
        XCTAssertEqual(saved.applicationLaunchState, fixture.initial.applicationLaunchState)
        XCTAssertEqual(saved.compatibilityEntries, fixture.initial.compatibilityEntries)
        XCTAssertEqual(saved.providerRegistry, fixture.initial.providerRegistry)
        XCTAssertEqual(fixture.presentation.saved?.id, saved.id)
        XCTAssertEqual(fixture.presentation.status, .saved)
        XCTAssertNil(fixture.presentation.review)
        XCTAssertEqual(fixture.decisionCount, 1)
    }

    func testResetPreviewPreservesVisibilityAndOtherOwnersAndDiscardsWithoutWriting() async throws {
        let fixture = try SettingsFixture(enabled: ["SET-071", "SET-053", "SET-151"])
        await fixture.presentation.reload()
        await fixture.presentation.preview(.resetLogging)
        let review = try XCTUnwrap(fixture.presentation.review)
        XCTAssertEqual(Set(review.changes.map { $0.id.rawValue }), ["SET-053", "SET-151"])
        XCTAssertEqual(review.changes.map(\.after), [false, false])
        fixture.presentation.discardReview()
        await fixture.presentation.save(reviewID: review.id)
        let discarded = await fixture.store.read()
        XCTAssertEqual(discarded, fixture.initial)
        XCTAssertEqual(fixture.decisionCount, 0)

        await fixture.presentation.preview(.resetLogging)
        let current = try XCTUnwrap(fixture.presentation.review)
        await fixture.presentation.save(reviewID: current.id)
        let reset = await fixture.store.read()
        XCTAssertEqual(fixture.presentation.saved?.showsDeveloperOptions, true)
        XCTAssertEqual(fixture.presentation.saved?.operationsLoggingEnabled, false)
        XCTAssertEqual(fixture.presentation.saved?.rows.first { $0.id.rawValue == "SET-151" }?.isOn, false)
        XCTAssertEqual(reset.compatibilityEntries, fixture.initial.compatibilityEntries)
        XCTAssertEqual(reset.applicationLaunchState, fixture.initial.applicationLaunchState)
        XCTAssertEqual(reset.setting(try SettingID("SET-040")), fixture.initial.setting(try SettingID("SET-040")))
    }

    func testWrongReviewOrStaleSavedRevisionCannotReachTheDecisionOwner() async throws {
        let fixture = try SettingsFixture()
        await fixture.presentation.reload()
        await fixture.presentation.preview(.set(try SettingID(M18Settings.debugModeSettingID), true))
        let review = try XCTUnwrap(fixture.presentation.review)
        await fixture.presentation.save(reviewID: UUID())
        XCTAssertEqual(fixture.presentation.review?.id, review.id)
        try await fixture.store.advanceRevision()
        await fixture.presentation.save(reviewID: review.id)
        XCTAssertEqual(fixture.presentation.status, .failed(.staleGeneration))
        XCTAssertTrue(fixture.presentation.needsReadback)
        XCTAssertEqual(fixture.decisionCount, 0)
        let writes = await fixture.store.writes
        XCTAssertEqual(writes, 0)
    }

    func testDeclinedExpiredAndForeignApprovalsLeaveTheSavedSnapshotIntact() async throws {
        for outcome in [FailureCode.userRejected, .deadlineExceeded, .staleGeneration] {
            let fixture = try SettingsFixture()
            fixture.answer = { request in
                switch outcome {
                case .userRejected:
                    return SettingsFixture.approval(request, choice: .reject)
                case .deadlineExceeded:
                    fixture.clock.advance(to: request.deadline.instant)
                    return SettingsFixture.approval(request)
                default:
                    return DecisionAnswer(requestID: request.id, operationID: fixture.ids.operation(999),
                        attemptID: request.attemptID, generations: request.generations, choice: .approve)
                }
            }

            await fixture.presentation.reload()
            await fixture.presentation.preview(.set(try SettingID(M18Settings.debugModeSettingID), true))
            let review = try XCTUnwrap(fixture.presentation.review)
            await fixture.presentation.save(reviewID: review.id)
            XCTAssertEqual(fixture.presentation.status, .failed(outcome))
            let current = await fixture.store.read()
            XCTAssertEqual(current, fixture.initial)
        }
    }

    func testInactiveSceneFencesLateApproval() async throws {
        let fixture = try SettingsFixture()
        let hold = SettingsTestGate()
        fixture.answer = { request in
            await hold.wait()
            return SettingsFixture.approval(request)
        }
        await fixture.presentation.reload()
        await fixture.presentation.preview(.set(try SettingID(M18Settings.debugModeSettingID), true))
        let review = try XCTUnwrap(fixture.presentation.review)
        let operation = Task { await fixture.presentation.save(reviewID: review.id) }
        await hold.arrival()
        fixture.scene = nil
        fixture.presentation.suspend()
        await hold.release()
        await operation.value
        let actual = await fixture.store.read()
        XCTAssertEqual(actual, fixture.initial)
        XCTAssertTrue(fixture.presentation.needsReadback)
        XCTAssertNil(fixture.presentation.review)
    }

    func testInterruptedCommitRequiresReadbackAfterTheWriterSettles() async throws {
        let fixture = try SettingsFixture()
        let hold = SettingsTestGate()
        await fixture.store.holdNextCommit(at: hold)
        await fixture.presentation.reload()
        await fixture.presentation.preview(.set(try SettingID(M18Settings.debugModeSettingID), true))
        let review = try XCTUnwrap(fixture.presentation.review)
        let operation = Task { await fixture.presentation.save(reviewID: review.id) }
        await hold.arrival()

        fixture.presentation.suspend()
        fixture.scene = .init(sceneID: .init(), registration: .init(generation: 2), activitySequence: 1)
        await fixture.presentation.reload()
        XCTAssertFalse(fixture.presentation.canEdit)
        XCTAssertTrue(fixture.presentation.needsReadback)
        XCTAssertNil(fixture.presentation.review)

        await hold.release()
        await operation.value
        XCTAssertEqual(fixture.presentation.saved?.id, fixture.initial.id)
        XCTAssertTrue(fixture.presentation.needsReadback)
        let writes = await fixture.store.writes
        XCTAssertEqual(writes, 1)

        await fixture.presentation.reload()
        XCTAssertTrue(fixture.presentation.canEdit)
        XCTAssertEqual(fixture.presentation.saved?.showsDeveloperOptions, true)
    }

    func testMissingOrForeignScopeNeverSubstitutesDefaultsForSavedReadback() async throws {
        let fixture = try SettingsFixture()
        fixture.scene = nil
        await fixture.presentation.reload()
        XCTAssertNil(fixture.presentation.saved)
        XCTAssertEqual(fixture.presentation.status, .failed(.unavailable))
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-011"), .unavailable)

        fixture.scene = .init(sceneID: .init(), registration: .init(generation: 2), activitySequence: 1)
        await fixture.presentation.reload()
        let original = try XCTUnwrap(fixture.presentation.saved)
        fixture.failNextLoad = true
        await fixture.presentation.reload()
        XCTAssertEqual(fixture.presentation.saved?.id, original.id)
        XCTAssertEqual(fixture.presentation.status, .failed(.unavailable))
        XCTAssertFalse(String(describing: fixture.presentation.status).contains(SettingsFixture.privateSentinel))
        XCTAssertFalse(fixture.presentation.canEdit)
        XCTAssertEqual(fixture.presentation.compatibilityStatus(for: "SET-037"), .unavailable)
    }

    func testStorageFailureDoesNotReplaceLastGoodPreferences() async throws {
        let fixture = try SettingsFixture(enabled: ["SET-053"])
        await fixture.presentation.reload()
        await fixture.presentation.preview(.resetLogging)
        let review = try XCTUnwrap(fixture.presentation.review)
        await fixture.store.setOutcome(.reject)
        await fixture.presentation.save(reviewID: review.id)
        let actual = await fixture.store.read()
        XCTAssertEqual(actual, fixture.initial)
        XCTAssertEqual(fixture.presentation.status, .failed(.persistenceFailure))
        XCTAssertTrue(fixture.presentation.saved?.operationsLoggingEnabled == true)
    }

    func testUncertainCommitFreezesEditsUntilReadbackWithoutRedispatch() async throws {
        for mode in [SettingsFixtureStore.Outcome.commitThenLoseReceipt, .returnOldReceipt, .partial] {
            let fixture = try SettingsFixture()
            await fixture.presentation.reload()
            await fixture.presentation.preview(.set(try SettingID(M18Settings.debugModeSettingID), true))
            let review = try XCTUnwrap(fixture.presentation.review)
            await fixture.store.setOutcome(mode)
            await fixture.presentation.save(reviewID: review.id)
            XCTAssertTrue(fixture.presentation.needsReadback)
            XCTAssertEqual(fixture.presentation.saved?.id, fixture.initial.id)
            XCTAssertEqual(fixture.presentation.status, .failed(mode == .partial ? .partialEffect : .unknownOutcome))
            await fixture.presentation.save(reviewID: review.id)
            let writes = await fixture.store.writes
            XCTAssertEqual(writes, 1)
            await fixture.presentation.reload()
            XCTAssertFalse(fixture.presentation.needsReadback)
            XCTAssertEqual(fixture.presentation.saved?.showsDeveloperOptions, true)
        }
    }
}

@MainActor
private final class SettingsFixture {
    static let privateSentinel = "fixture-private-settings-reference"
    let ids = DeterministicTestIdentifiers(namespace: 127)
    let instant = Date(timeIntervalSince1970: 1_722_000_000)
    let clock = SettingsFixtureClock()
    let scope: SettingScope
    let schema: SettingSchema
    let initial: ConfigSnapshot
    let store: SettingsFixtureStore
    var scene: IdentityDecisionScene? = .init(sceneID: .init(), registration: .init(generation: 1), activitySequence: 1)
    var failNextLoad = false
    var decisionCount = 0
    var answer: (DecisionRequest) async -> DecisionAnswer = { SettingsFixture.approval($0) }

    init(enabled: [String] = []) throws {
        let selectedScope = try SettingScope(installationID: ids.installation())
        scope = selectedScope
        let descriptors = try M18Settings.configurationDescriptors() + M01Settings.configurationDescriptors()
            + ProviderSettings.configurationDescriptors() + M05Settings.configurationDescriptors()
        schema = try SettingSchema(descriptors: descriptors)
        var settings = try enabled.map { raw in
            ConfigurationSetting(identity: SettingIdentity(id: try SettingID(raw), scope: selectedScope),
                                 value: SettingValue(boolean: true), businessOwner: .diagnostics)
        }
        settings.append(ConfigurationSetting(identity: SettingIdentity(id: try SettingID("SET-040"), scope: scope),
                                             value: SettingValue(boolean: false), businessOwner: .application))
        initial = try ConfigSnapshot(id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 3)), scope: scope, settings: settings,
            compatibilityEntries: [
                try ConfigurationCompatibilityEntry(legacyKey: "menuAnisetteServersList",
                                                      value: SettingValue(stringList: [Self.privateSentinel])),
                try ConfigurationCompatibilityEntry(legacyKey: "freeAcctAppIdDeletion", value: SettingValue(boolean: true)),
                try ConfigurationCompatibilityEntry(legacyKey: Self.privateSentinel, value: SettingValue(boolean: true)),
            ], applicationLaunchState: M01LaunchState(firstLaunch: nil, hasCompletedOnboarding: true))
        store = SettingsFixtureStore(initial: initial, schema: schema, wall: instant)
    }

    lazy var presentation = SettingsPresentation(load: { [weak self] in
        guard let self else { throw CancellationError() }
        return try await self.access()
    }, scene: { [weak self] in self?.scene }, decide: { [weak self] request, _, _ in
        guard let self else { throw CancellationError() }
        self.decisionCount += 1
        return await self.answer(request)
    }, clock: clock, wallClock: SettingsFixtureWallClock(value: instant))

    func access() throws -> SettingsConfigurationAccess {
        if failNextLoad {
            failNextLoad = false
            throw NSError(domain: Self.privateSentinel, code: 999)
        }
        return SettingsConfigurationAccess(scope: scope, configuration: store, schema: schema)
    }

    static func approval(_ request: DecisionRequest, choice: DecisionChoice = .approve) -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                       generations: request.generations, choice: choice)
    }
}

private struct SettingsFixtureWallClock: ConfigurationWorkflowClock {
    let value: Date
    func now() -> Date { value }
}

private final class SettingsFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value = MonotonicInstant(uptimeNanoseconds: 50)
    func now() -> MonotonicInstant { lock.withLock { value } }
    func advance(to next: MonotonicInstant) { lock.withLock { value = next } }
}

private actor SettingsFixtureStore: ConfigurationPort {
    enum Outcome: Equatable { case success, reject, commitThenLoseReceipt, returnOldReceipt, partial }
    private var current: ConfigSnapshot
    private let schema: SettingSchema
    private let definitions: [SettingID: SettingDefinition]
    private let wall: Date
    private var outcome: Outcome = .success
    private var commitGate: SettingsTestGate?
    private(set) var writes = 0

    init(initial: ConfigSnapshot, schema: SettingSchema, wall: Date) {
        current = initial
        self.schema = schema
        self.wall = wall
        definitions = Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map { ($0.id, $0.definition) })
    }

    func read() -> ConfigSnapshot { current }
    func setOutcome(_ value: Outcome) { outcome = value }
    func holdNextCommit(at gate: SettingsTestGate) { commitGate = gate }

    func advanceRevision() throws {
        let next = ConfigSnapshotID(scope: current.id.scope, schemaVersion: current.schemaVersion,
                                    revision: try current.revision.successor())
        current = try replacement(id: next, settings: current.settings)
    }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard current.scope == scope else { throw Self.failure(.staleGeneration) }
        guard schema.validateSnapshot(current).isEmpty else { throw Self.failure(.integrityFailure) }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        let result = try draft.validate(against: current, definitions: definitions, expectedRevision: expectedRevision,
                                       currentGenerations: ContextGenerations(), at: wall)
        return try ChangePlan(id: UUID(), validation: result)
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        if let commitGate {
            self.commitGate = nil
            await commitGate.wait()
        }
        try plan.validateForCommit(current: current, currentGenerations: ContextGenerations(), at: wall)
        if outcome == .reject { throw Self.failure(.persistenceFailure) }
        let previous = current
        var rows = current.settings
        for change in plan.validation.changes {
            rows.removeAll { $0.identity == change.identity }
            if case .set(let value) = change.action {
                rows.append(ConfigurationSetting(identity: change.identity, value: value, businessOwner: .diagnostics))
            }
        }
        current = try replacement(id: plan.proposedSnapshotID, settings: rows)
        writes += 1
        if outcome == .commitThenLoseReceipt { throw Self.failure(.unknownOutcome, certainty: .unknown) }
        if outcome == .partial { throw Self.failure(.partialEffect, certainty: .partial) }
        return outcome == .returnOldReceipt ? previous : current
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw Self.failure(.unavailable)
    }

    private func replacement(id: ConfigSnapshotID, settings: [ConfigurationSetting]) throws -> ConfigSnapshot {
        try ConfigSnapshot(id: id, scope: current.scope, settings: settings,
                           compatibilityEntries: current.compatibilityEntries,
                           applicationLaunchState: current.applicationLaunchState, providerRegistry: current.providerRegistry)
    }

    private static func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: FailureClassification(domain: .configuration, code: code, phase: .committing,
            retry: .never, effectCertainty: certainty, recoveryAction: .none))
    }
}

private actor SettingsTestGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            waiter = continuation
            arrived?.resume()
            arrived = nil
        }
    }

    func arrival() async {
        guard waiter == nil else { return }
        await withCheckedContinuation { arrived = $0 }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}
