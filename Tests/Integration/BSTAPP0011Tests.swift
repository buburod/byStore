import ByStoreDomain
import Foundation
import XCTest
@testable import ByStore
#if os(iOS)
import AppIntents
#endif

@MainActor
final class BSTAPP0011Tests: XCTestCase {
    func testViewSelectsExactInstalledDetailAndNeverDonatesOrSubmitsOwnerWork() async throws {
        let fixture = try ShortcutFixture()
        let model = InstalledAppsModel(access: fixture.access, decide: nil, scene: { fixture.scene?.registration })
        await model.appear(fixture.scene?.context)?.value
        let service = fixture.service(show: { try model.showFromShortcut($0) })
        let receipt = try await service.view(fixture.reference, interaction: .foreground)

        XCTAssertEqual(model.detail, InstalledSlotIdentity(key: fixture.record.key,
                                                           installedID: fixture.record.installedApplicationID))
        XCTAssertEqual(receipt.command.route.host, .action)
        XCTAssertEqual(receipt.command.scope, fixture.record.scope)
        XCTAssertEqual(receipt.command.target.revision, fixture.record.revision)
        XCTAssertEqual(receipt.command.request.context, fixture.scene?.context)
        XCTAssertEqual(receipt.command.request, fixture.reads.last)
        XCTAssertTrue(fixture.donationCommands.isEmpty)

        fixture.record = try fixture.makeRecord(revision: 5)
        await requireFailure(.staleGeneration) { try await service.view(fixture.reference, interaction: .foreground) }
        XCTAssertEqual(model.selectedSlot?.record?.revision, receipt.command.target.revision)
        await model.reload()?.value
        let updated = try await service.view(fixture.reference, interaction: .foreground)
        XCTAssertEqual(updated.command.target.revision, fixture.record.revision)
    }

    func testEntityOptionsRequireCurrentActiveReadbackAndAnUnexpiredInstallation() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let valid = try await service.options()
        XCTAssertEqual(valid.map(\.reference), [fixture.reference])
        for presence in [InstalledApplicationPresence.absent, .partial, .unknown] {
            fixture.presence = presence
            let options = try await service.options()
            XCTAssertTrue(options.isEmpty)
            await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        }
        fixture.presence = .present
        fixture.level = .serviceAcknowledged
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        fixture.level = .independentlyObserved
        fixture.record = try fixture.makeRecord(activity: .inactive)
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        fixture.record = try fixture.makeRecord(expired: true)
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        XCTAssertTrue(fixture.shown.isEmpty)
    }

    func testLegacyAndMalformedReferencesNeverResolveByBundleNameOrAlias() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let legacy = fixture.record.key.effectiveBundleID.rawValue
        XCTAssertThrowsError(try ViewAppReference(shortcutID: legacy)) { XCTAssertEqual(($0 as? Failure)?.code, .unavailable) }
        XCTAssertThrowsError(try ViewAppReference(shortcutID: "installed-v1:no-id")) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try ViewAppReference(shortcutID: String(repeating: "a", count: 1000)))
        let options = try await service.options(for: [legacy, "installed-v1:invalid"])
        XCTAssertTrue(options.isEmpty)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(try ViewAppReference(shortcutID: fixture.reference.shortcutID), fixture.reference)

        fixture.record = try fixture.makeRecord(id: InstalledAppID(fixture.ids.operation(8).rawValue))
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        let reselected = try await service.options()
        XCTAssertEqual(reselected.map(\.reference), [ViewAppReference(fixture.record)])
        XCTAssertTrue(fixture.shown.isEmpty)
    }

    func testUnregisteredRouteHeadlessInvocationAndUnavailableSceneFailBeforeDispatch() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        fixture.routeRegistered = false
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        fixture.routeRegistered = true
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .backgroundReadOnly) }
        fixture.scene = nil
        await requireFailure(.unavailable) { try await service.viewAndDonate(fixture.reference) }
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(fixture.shown.isEmpty)
        XCTAssertTrue(fixture.donationCommands.isEmpty)
    }

    func testForeignRecordsAndMismatchedReadReceiptsAreRejected() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let own = fixture.record
        fixture.record = try fixture.makeRecord(account: fixture.ids.account(2))
        await requireFailure(.invalidInput) { try await service.view(fixture.reference, interaction: .foreground) }
        fixture.scene = try fixture.makeScene(account: fixture.ids.account(2))
        XCTAssertEqual(fixture.record.installedApplicationID, own.installedApplicationID)
        // Even a legitimately reused installed ID cannot move an old shortcut to another account.
        await requireFailure(.unavailable) { try await service.view(fixture.reference, interaction: .foreground) }
        let options = try await service.options()
        XCTAssertEqual(options.map(\.reference), [ViewAppReference(fixture.record)])
        XCTAssertNotEqual(options.first?.reference, fixture.reference)
        fixture.scene = try fixture.makeScene()
        fixture.record = own
        fixture.replaceReadOperation = true
        await requireFailure(.staleGeneration) { try await service.view(fixture.reference, interaction: .foreground) }
        XCTAssertTrue(fixture.shown.isEmpty)
    }

    func testSceneAccountSessionAndRouteChangesAfterReadDoNotNavigateOrDonate() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let current = try XCTUnwrap(fixture.scene)
        let nextRegistration = ViewAppScene(
            registration: IdentityDecisionScene(sceneID: current.registration.sceneID,
                registration: SceneRegistrationIdentity(generation: 2), activitySequence: 2),
            context: current.context
        )
        let nextAccount = try fixture.makeScene(account: fixture.ids.account(2))
        let nextSession = try fixture.makeScene(session: 2)

        for replacement in [nextRegistration, nextAccount, nextSession] {
            fixture.scene = current
            fixture.afterRead = { fixture.scene = replacement }
            await requireFailure(.staleGeneration) { try await service.viewAndDonate(fixture.reference) }
        }
        fixture.scene = current
        fixture.afterRead = { fixture.routeRegistered = false }
        await requireFailure(.unavailable) { try await service.viewAndDonate(fixture.reference) }
        XCTAssertTrue(fixture.shown.isEmpty)
        XCTAssertTrue(fixture.donationCommands.isEmpty)
    }

    func testCancellationDeadlineAndStorageFailureNeverDeliverASlot() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let beforeRead = Task { @MainActor in
            try await service.view(fixture.reference, interaction: .foreground)
        }
        beforeRead.cancel()
        await requireFailure(.cancelled) { try await beforeRead.value }
        XCTAssertTrue(fixture.reads.isEmpty)

        let readGate = ShortcutLatch()
        fixture.afterRead = { await readGate.wait() }
        let afterRead = Task { try await service.view(fixture.reference, interaction: .foreground) }
        await readGate.arrival()
        afterRead.cancel()
        await readGate.release()
        await requireFailure(.cancelled) { try await afterRead.value }

        fixture.afterRead = { fixture.clock.set(20) }
        await requireFailure(.deadlineExceeded) { try await service.view(fixture.reference, interaction: .foreground) }
        fixture.clock.set(10)
        fixture.afterRead = nil
        fixture.readError = viewAppFailure(.persistenceFailure)
        await requireFailure(.persistenceFailure) { try await service.view(fixture.reference, interaction: .foreground) }
        XCTAssertTrue(fixture.shown.isEmpty)
    }

    func testOnlyExactNavigationReadbackAllowsDonation() async throws {
        let fixture = try ShortcutFixture()
        let first = fixture.service()
        let previous = try await first.view(fixture.reference, interaction: .foreground)
        let mismatched = fixture.service(show: { _ in previous })
        await requireFailure(.integrityFailure) { try await mismatched.viewAndDonate(fixture.reference) }
        XCTAssertTrue(fixture.donationCommands.isEmpty)
    }

    func testSimultaneousAndRepeatedDonationsHaveOneOwnerSubmission() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let gate = ShortcutLatch()
        fixture.afterSubmit = { await gate.wait() }
        let first = Task { try await service.viewAndDonate(fixture.reference) }
        await gate.arrival()
        let pending = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(pending.donation, .pending)
        await gate.release()
        let completed = try await first.value
        XCTAssertEqual(completed.donation, .acknowledged)
        XCTAssertEqual(fixture.donationCommands, [completed.navigation.command])
        let repeated = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(repeated.donation, .alreadyAcknowledged)
        XCTAssertEqual(fixture.donationCommands.count, 1)
    }

    func testCancelledDonationKeepsAuthoritativeAcknowledgementAndExactCleanup() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        let gate = ShortcutLatch()
        fixture.afterSubmit = { await gate.wait() }
        let task = Task { try await service.viewAndDonate(fixture.reference) }
        await gate.arrival()
        task.cancel()
        await gate.release()
        let result = try await task.value
        let failure = try donationFailure(result)
        XCTAssertEqual(failure.code, .cancelled)
        XCTAssertEqual(failure.effectCertainty, .confirmed)
        let repeated = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(repeated.donation, .alreadyAcknowledged)

        let own = fixture.scene
        fixture.scene = try fixture.makeScene(account: fixture.ids.account(2))
        await requireFailure(.unavailable) { try await service.withdrawDonation(fixture.reference) }
        XCTAssertTrue(fixture.withdrawn.isEmpty)
        fixture.scene = own
        fixture.presence = .absent
        try await service.withdrawDonation(fixture.reference)
        XCTAssertEqual(fixture.withdrawn, [result.navigation.command])
    }

    func testPartialAndUnknownDonationsKeepOriginalAttemptUntilExactReconciliation() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        fixture.submitError = viewAppFailure(.partialEffect, effect: .partial)
        let first = try await service.viewAndDonate(fixture.reference)
        let failure = try donationFailure(first)
        XCTAssertEqual(failure.code, .partialEffect)
        XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        XCTAssertEqual(failure.operationID, first.navigation.command.request.operationID)
        fixture.submitError = nil

        let repeated = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(try donationFailure(repeated), failure)
        XCTAssertEqual(fixture.donationCommands.count, 1)
        fixture.reconcile = { _ in .absent(repeated.navigation.command) }
        await requireFailure(.unknownOutcome) { try await service.reconcileDonation(fixture.reference) }
        let stillPending = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(try donationFailure(stillPending), failure)
        fixture.reconcile = { .absent($0) }
        try await service.reconcileDonation(fixture.reference)

        let acknowledged = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(acknowledged.donation, .acknowledged)
        XCTAssertEqual(fixture.donationCommands, [first.navigation.command, acknowledged.navigation.command])
    }

    func testKnownPreDispatchFailureCanRetryAndCleanupFailureIsRedactedAndFenced() async throws {
        let fixture = try ShortcutFixture()
        let service = fixture.service()
        fixture.submitError = viewAppFailure(.unavailable)
        let first = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(try donationFailure(first).code, .unavailable)
        fixture.submitError = nil
        let accepted = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(accepted.donation, .acknowledged)

        fixture.cleanupError = NSError(domain: fixture.record.key.effectiveBundleID.rawValue, code: 91,
                                       userInfo: [NSLocalizedDescriptionKey: "PRIVATE-CLEANUP-SENTINEL"])
        let failure = await requireFailure(.unknownOutcome) { try await service.withdrawDonation(fixture.reference) }
        XCTAssertEqual(failure?.operationID, accepted.navigation.command.request.operationID)
        XCTAssertEqual(failure?.phase, .cleaning)
        let options = try await service.options()
        for value in [String(reflecting: failure), String(reflecting: options),
                      String(reflecting: accepted), String(describing: fixture.reference)] {
            for sentinel in ["PRIVATE-CLEANUP-SENTINEL", "Private Fixture Name",
                             fixture.record.key.effectiveBundleID.rawValue, fixture.reference.shortcutID,
                             fixture.ids.account().rawValue.uuidString] {
                XCTAssertFalse(value.contains(sentinel))
            }
        }
        let repeated = try await service.viewAndDonate(fixture.reference)
        XCTAssertEqual(try donationFailure(repeated), failure)
        XCTAssertEqual(fixture.donationCommands.count, 2)
    }

    #if os(iOS)
    func testAppHostedShortcutMetadataAndUncomposedIntentFailClosed() async throws {
        XCTAssertTrue(ViewAppNavigation.hasRegisteredScheme(Bundle.main))
        XCTAssertFalse(ViewAppNavigation.hasRegisteredScheme(Bundle(for: Self.self)))
        guard #available(iOS 16, *) else { return }
        let fixture = try ShortcutFixture()
        let entity = ViewAppEntity(ViewAppOption(reference: fixture.reference, name: fixture.name))
        let query = ViewAppEntityQuery()
        let suggestions = try await query.suggestedEntities()
        let matches = try await query.entities(for: [entity.id])
        XCTAssertTrue(suggestions.isEmpty)
        XCTAssertTrue(matches.isEmpty)
        XCTAssertEqual(ByStoreShortcuts.appShortcuts.count, 1)
        do {
            _ = try await ViewAppIntent(app: entity).perform()
            XCTFail("No production command ingress was composed for this test")
        } catch let failure as ViewAppIntentFailure {
            XCTAssertEqual(failure.code, .unavailable)
        }
    }

    func testAppHostedIntentUsesComposedInventoryAndNeverRedonates() async throws {
        guard #available(iOS 16, *) else { return }
        let fixture = try ShortcutFixture()
        let ingress = ViewAppIntentIngress()
        try await ingress.register(fixture.service())
        await requireFailure(.conflictingIdentity) { try await ingress.register(fixture.service()) }
        let query = ViewAppEntityQuery(ingress: ingress)
        let entities = try await query.suggestedEntities()
        let entity = try XCTUnwrap(entities.first)
        let matches = try await query.entities(for: [entity.id, fixture.record.key.effectiveBundleID.rawValue])
        XCTAssertEqual(matches.map(\.id), [entity.id])
        _ = try await ViewAppIntent(app: entity, ingress: ingress).perform()
        XCTAssertEqual(fixture.shown.last?.target.installedApplicationID, fixture.record.installedApplicationID)
        XCTAssertTrue(fixture.donationCommands.isEmpty)
    }
    #endif

    @discardableResult
    private func requireFailure<T>(_ code: FailureCode, _ work: () async throws -> T,
                                   file: StaticString = #filePath, line: UInt = #line) async -> Failure? {
        do {
            _ = try await work()
            XCTFail("Expected \(code)", file: file, line: line)
            return nil
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            return failure
        }
    }

    private func donationFailure(_ outcome: ViewAppDonationOutcome) throws -> Failure {
        let failure: Failure? = if case .failed(let reason) = outcome.donation { reason } else { nil }
        return try XCTUnwrap(failure)
    }
}

@MainActor
private final class ShortcutFixture {
    let ids = DeterministicTestIdentifiers(namespace: 109)
    let clock = ShortcutClock()
    let wall = Date(timeIntervalSince1970: 1_700_000_000)
    let name: CatalogText
    let team = AppleTeamID(rawValue: "TEAM123456")
    let reference: ViewAppReference
    var scene: ViewAppScene?
    var record: InstalledApplicationRecord
    var presence = InstalledApplicationPresence.present
    var level = EvidenceLevel.independentlyObserved
    var routeRegistered = true
    var replaceReadOperation = false
    var afterRead: (() async -> Void)?
    var afterSubmit: (() async -> Void)?
    var readError: Failure?
    var submitError: Failure?
    var cleanupError: (any Error)?
    var reconcile: ((ViewAppCommand) -> ViewAppDonationReconciliation)?
    private(set) var reads: [InstalledInventoryRequest] = []
    private(set) var shown: [ViewAppCommand] = []
    private(set) var donationCommands: [ViewAppCommand] = []
    private(set) var withdrawn: [ViewAppCommand] = []

    init() throws {
        name = try CatalogText("Private Fixture Name")
        record = try Self.record(ids: ids, account: ids.account(), team: team, id: InstalledAppID(ids.operation(5).rawValue), wall: wall)
        reference = ViewAppReference(record)
        scene = try makeScene()
    }

    var access: InstalledAppsAccess {
        InstalledAppsAccess(owner: NoShortcutMutation(), clock: clock,
            deadline: { MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20)) },
            read: { try await self.read($0) },
            readResult: { _ in throw viewAppFailure(.invariantViolation) }, authorizeRecovery: nil)
    }

    func service(show: (@MainActor @Sendable (ViewAppCommand) throws -> ViewAppNavigationReceipt)? = nil)
        -> ViewAppAndShortcutDonation {
        ViewAppAndShortcutDonation(currentScene: { self.scene }, inventory: access,
            navigation: ViewAppNavigation(isRegistered: { $0 == .action && self.routeRegistered },
                show: show ?? { command in
                    self.shown.append(command)
                    return ViewAppNavigationReceipt(command: command)
                }),
            donation: ViewAppDonationOwner(submit: { try await self.submit($0, $1) }, observe: { command in
                guard let reconcile = self.reconcile else { throw viewAppFailure(.unavailable) }
                return reconcile(command)
            }), now: { [wall] in wall })
    }

    func makeScene(account: AccountID? = nil, session: UInt64 = 1) throws -> ViewAppScene {
        let scope = try Scope(installationID: ids.installation(), accountID: account ?? ids.account(),
                              teamID: team, deviceID: ids.device())
        let context = try InstalledAppsContext(scope: scope, configurationRevision: ConfigurationRevision(rawValue: 5),
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1),
                session: SessionGeneration(rawValue: session), team: TeamGeneration(rawValue: 1),
                device: DeviceGeneration(rawValue: 1)))
        let registration = IdentityDecisionScene(sceneID: ScenePresentationID(ids.request(2).rawValue),
            registration: SceneRegistrationIdentity(generation: 1, nonce: ids.request(3).rawValue), activitySequence: 1)
        return ViewAppScene(registration: registration, context: context)
    }

    func makeRecord(id: InstalledAppID? = nil, account: AccountID? = nil, revision: UInt64 = 4,
                    activity: InstalledApplicationActivity = .active, expired: Bool = false) throws -> InstalledApplicationRecord {
        try Self.record(ids: ids, account: account ?? ids.account(), team: team, id: id ?? record.installedApplicationID,
                        wall: wall, revision: revision, activity: activity, expired: expired)
    }

    private static func record(ids: DeterministicTestIdentifiers, account: AccountID, team: AppleTeamID, id: InstalledAppID,
                               wall: Date, revision: UInt64 = 4, activity: InstalledApplicationActivity = .active,
                               expired: Bool = false) throws -> InstalledApplicationRecord {
        let key = InstalledApplicationKey(deviceID: ids.device(), effectiveBundleID: EffectiveBundleID(rawValue: "org.fixture.private-slot"))
        let scope = try Scope(installationID: ids.installation(), accountID: account, teamID: team,
                              deviceID: ids.device(), appID: .installed(key))
        return try InstalledApplicationRecord(installedApplicationID: id, key: key,
            revision: InstalledApplicationRevision(rawValue: revision), scope: scope,
            mainBundlePath: BundleRelativePath(rawValue: "Payload/Fixture.app"),
            originalMainBundleID: OriginalBundleID(rawValue: "org.fixture.original"), extensions: [],
            profileBindings: [], version: "1.0", installedAt: wall.addingTimeInterval(-20),
            expiresAt: wall.addingTimeInterval(expired ? 0 : 20), activity: activity,
            evidence: RedactedEvidence(level: .independentlyObserved))
    }

    private func read(_ request: InstalledInventoryRequest) async throws -> InstalledInventory {
        reads.append(request)
        if let readError { throw readError }
        let reply = replaceReadOperation
            ? InstalledInventoryRequest(context: request.context, operationID: ids.operation(32), deadline: request.deadline)
            : request
        let state = try AppInstalledStateSnapshot(operationID: reply.operationID, scope: record.scope,
            generations: reply.context.generations, key: record.key, presence: presence,
            currentRecord: presence == .present ? record : nil, lastKnownGoodRecord: record,
            observedAt: wall, evidence: RedactedEvidence(level: level))
        let result = InstalledInventory(request: reply, revision: record.revision.rawValue,
            slots: [InstalledSlot(name: name, state: state, targets: [], offers: [:], update: nil, retainedArtifact: nil)],
            refreshOrder: [], operations: [])
        await afterRead?()
        return result
    }

    private func submit(_ command: ViewAppCommand, _ option: ViewAppOption) async throws -> ViewAppDonationReceipt {
        XCTAssertEqual(option.reference, ViewAppReference(record))
        donationCommands.append(command)
        if let submitError { throw submitError }
        await afterSubmit?()
        return ViewAppDonationReceipt(command: command, withdraw: {
            self.withdrawn.append(command)
            if let error = self.cleanupError { throw error }
        })
    }
}

private final class ShortcutClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: UInt64) { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: value) } }
}

private actor ShortcutLatch {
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
        if waiter == nil { await withCheckedContinuation { arrived = $0 } }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}

private struct NoShortcutMutation: AppManagementPort {
    func prepare(_ command: AppCommand, context: SelectionContext) async throws -> AppPlan { try unexpected() }
    func submit(_ plan: AppPlan, idempotencyKey: RequestID) async throws -> OperationHandle { try unexpected() }
    func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle { try unexpected() }
    func snapshot(_ id: OperationID) async throws -> OperationSnapshot { try unexpected() }
    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try unexpected()
    }
    func cancel(_ id: OperationID) async throws -> CancelDisposition { try unexpected() }
    func reconcile(_ id: OperationID) async throws -> RecoveryPlan { try unexpected() }

    private func unexpected<T>() throws -> T {
        XCTFail("View App has no command mutation or operation feed authority")
        throw viewAppFailure(.invariantViolation)
    }
}
