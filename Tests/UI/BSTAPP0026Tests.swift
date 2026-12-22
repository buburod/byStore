import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0026Tests: XCTestCase {
    func testDirectPathShowsIndependentPrerequisitesBeforeAuthorizedHandoff() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.request.executionPath, .direct)
        XCTAssertEqual(review.request.capabilityRequest.capability, .debugAttach)
        XCTAssertEqual(review.facts.count, 7)
        XCTAssertTrue(model.canSubmit)
        let before = await f.owner.submissions
        XCTAssertTrue(before.isEmpty)
        try await f.owner.setSnapshot(f.operation(review.request, state: .running))
        await model.submit(review)?.value
        XCTAssertEqual(model.progress, 0.5)
        XCTAssertEqual(model.outcome, .waiting)
        XCTAssertNil(model.submit(review))
        XCTAssertEqual(f.controls.disclosures, [.direct])
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [review.request])
    }

    func testLockdownAndServerRequestsKeepTheirOwnerCapabilitiesSeparate() async throws {
        let direct = try DeveloperFixture(protocolKind: .lockdown)
        let directModel = try await direct.prepare()
        XCTAssertEqual(directModel.review?.request.capabilityRequest.capability, .debugLaunch)

        let server = try DeveloperFixture()
        let serverModel = try await server.prepare(mode: .server)
        XCTAssertEqual(serverModel.review?.request.capabilityRequest.capability, .processQuery)
        XCTAssertEqual(serverModel.review?.request.executionPath, .server(server.origin))
        XCTAssertNil(serverModel.review?.request.consent)
        XCTAssertTrue(server.controls.disclosures.isEmpty)
    }

    func testMissingTargetProcessAndMissingServerCannotPrepare() async throws {
        let f = try DeveloperFixture()
        f.controls.selection = try f.selection(process: nil)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        XCTAssertFalse(model.canPrepare)
        XCTAssertNil(model.prepare())
        f.controls.selection = try f.selection(process: f.initial.process, server: nil)
        model.select(.server)
        XCTAssertFalse(model.canPrepare)
        XCTAssertNil(model.prepare())
        let planned = await f.owner.plans
        XCTAssertEqual(planned, 0)
    }

    func testLockedDeveloperModeOffWrongPIDAndImageFailuresStayIndependent() async throws {
        let f = try DeveloperFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        for kind in [DeveloperPrerequisiteKind.deviceUnlocked, .developerModeEnabled, .applicationRunning,
                     .compatibleDeveloperImage, .trustcacheAvailable, .manifestAvailable] {
            await f.owner.block(kind)
            await model.prepare()?.value
            let review = try XCTUnwrap(model.review)
            XCTAssertEqual(review.facts.filter { $0.state == .notSatisfied }.map(\.kind), [kind])
            XCTAssertFalse(model.canSubmit)
            XCTAssertNil(model.submit(review))
        }
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testUnqualifiedCapabilityAndFutureCapabilityEvidenceCannotEnableSubmission() async throws {
        let f = try DeveloperFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        await f.owner.setCapabilityStatus(.sourceAvailable)
        await model.prepare()?.value
        XCTAssertNotNil(model.review)
        XCTAssertFalse(model.canSubmit)

        await f.owner.setCapabilityStatus(.qualified(f.ids.observation()))
        await f.owner.futureCapability()
        await model.prepare()?.value
        XCTAssertNil(model.review)
        XCTAssertEqual(model.issue, .stale)
        XCTAssertFalse(model.canSubmit)
    }

    func testForeignDeviceAndWrongProcessReadbackCannotPopulateReview() async throws {
        let f = try DeveloperFixture()
        let foreign = try DeveloperFixture(deviceOrdinal: 12)
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        let request = try await foreign.owner.exampleRequest(foreign.initial, path: .direct)
        await f.owner.substitutePrerequisites(for: request)
        await model.prepare()?.value
        XCTAssertNil(model.review)
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.issue, .owner(.stale))

        let different = try f.selection(process: f.process(pid: 601))
        let wrongProcess = try await foreign.owner.exampleRequest(different, path: .direct)
        await f.owner.substitutePrerequisites(for: wrongProcess)
        await model.prepare()?.value
        XCTAssertNil(model.review)
        XCTAssertFalse(model.canSubmit)
    }

    func testServerAcknowledgmentAndProgressNeverPublishVerifiedGrant() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare(mode: .server)
        let review = try XCTUnwrap(model.review)
        let request = review.request
        let committed = try f.operation(request, state: .succeeded)
        try await f.attest(request, snapshot: committed, state: .serverAcknowledged(RedactedEvidence(level: .serviceAcknowledged)))
        await model.submit(review)?.value
        XCTAssertEqual(model.currentOutcome, .serverAcknowledged)
        XCTAssertFalse(model.canPrepare)
        XCTAssertTrue(model.currentOutcome?.message.contains("remains unverified") == true)
        XCTAssertEqual(f.controls.disclosures, [.server(f.origin)])
    }

    func testAttachmentAcknowledgmentIsSeparateFromCommittedIndependentGrant() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        try await f.attest(request, snapshot: f.operation(request, state: .running),
                           state: .attachmentAcknowledged(RedactedEvidence(level: .serviceAcknowledged)))
        await model.submit(review)?.value
        XCTAssertEqual(model.currentOutcome, .attachAcknowledged)
        f.clock.set(120)
        try await f.attest(request, snapshot: f.operation(request, state: .running),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)), observedAt: 120)
        await model.inspect()?.value
        XCTAssertNotEqual(model.currentOutcome, .verified)

        f.clock.set(130)
        try await f.attest(request, snapshot: f.operation(request, state: .succeeded, revision: 11),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)), observedAt: 130)
        await model.inspect()?.value
        XCTAssertEqual(model.currentOutcome, .verified)
    }

    func testGrantExpiresAndDoesNotSurviveRestartedProcessWithSamePID() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        try await f.attest(request, snapshot: f.operation(request, state: .succeeded),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)))
        await model.submit(review)?.value
        XCTAssertEqual(model.currentOutcome, .verified)
        XCTAssertFalse(model.canPrepare)
        await f.owner.clearBinding()
        await model.inspect()?.value
        XCTAssertNotEqual(model.currentOutcome, .verified)
        await f.owner.setBinding(f.binding(request))
        await model.inspect()?.value
        XCTAssertEqual(model.currentOutcome, .verified)
        f.controls.selection = try f.selection(process: f.process(pid: request.process.processID, generation: 2))
        XCTAssertEqual(model.currentOutcome, .invalidated)
        f.controls.selection = f.initial
        f.clock.set(500)
        XCTAssertEqual(model.currentOutcome, .invalidated)
        await model.inspect()?.value
        XCTAssertEqual(model.currentOutcome, .invalidated)
        XCTAssertTrue(model.canPrepare)
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [request])
    }

    func testCompletedAttemptAllowsSeparateReviewAfterProcessRestart() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        try await f.attest(request, snapshot: f.operation(request, state: .succeeded),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)))
        await model.submit(review)?.value
        f.controls.selection = try f.selection(process: f.process(pid: request.process.processID, generation: 2))
        await model.inspect()?.value
        XCTAssertTrue(model.canPrepare)
        await model.prepare()?.value
        XCTAssertNotEqual(model.review?.request.context.operation, request.context.operation)
        XCTAssertEqual(model.attempt?.request, request)
        let submitted = await f.owner.submissions
        XCTAssertEqual(submitted, [request])
    }

    func testWrongSessionAndForeignAttemptCannotReplaceExactOutcome() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        let other = try await f.owner.exampleRequest(f.initial, path: .direct, ordinal: 9)
        try await f.attest(other, snapshot: f.operation(other, state: .succeeded),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)))
        await model.submit(review)?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.attempt?.request, request)
        XCTAssertEqual(model.outcome, .recoveryRequired)

        try await f.attest(request, snapshot: f.operation(request, state: .succeeded),
            state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)), observationID: f.ids.observation(22).rawValue)
        await model.inspect()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertNotEqual(model.currentOutcome, .verified)
    }

    func testSessionGenerationChangedDuringReadIsRejected() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        try await f.attest(request, snapshot: f.operation(request, state: .succeeded),
                           state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)))
        let gate = DeveloperToolsTestGate()
        await f.owner.pauseSession(gate)
        let operation = try XCTUnwrap(model.submit(review))
        await gate.wait()
        await f.owner.setBinding(f.binding(request, generation: 2))
        await gate.release()
        await operation.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.outcome, .recoveryRequired)
    }

    func testReopenedUnknownAttemptUsesReadOnlyRecoveryAndNeverRedispatches() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        await f.owner.failSubmission()
        await model.submit(review)?.value
        XCTAssertEqual(model.outcome, .recoveryRequired)
        let original = try XCTUnwrap(model.attempt)
        let snapshot = try f.operation(request, state: .recoveryRequired)
        let recovery = try f.recovery(snapshot)
        try await f.attest(request, snapshot: snapshot, state: .unknown(recovery))
        await f.owner.setRecovery(recovery)

        let reopened = f.model(resuming: original)
        await reopened.appear(scene: f.sceneSource)?.value
        await reopened.inspectRecovery()?.value
        XCTAssertEqual(reopened.recovery, .reconcileEffects)
        XCTAssertEqual(reopened.attempt, original)
        XCTAssertNil(reopened.prepare())
        f.clock.set(500)
        XCTAssertEqual(reopened.currentOutcome, .recoveryRequired)
        XCTAssertNil(reopened.prepare())
        let submitted = await f.owner.submissions
        let requested = await f.owner.reconciliations
        XCTAssertEqual(submitted, [request])
        XCTAssertEqual(requested, [request.context.operation.operationID])
    }

    func testRecoveryObservationsForOldRevisionAndStorageFailurePreserveAttempt() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let request = review.request
        let initial = try f.operation(request, state: .recoveryRequired)
        let newer = try f.operation(request, state: .recoveryRequired, revision: 11)
        try await f.attest(request, snapshot: newer, state: .unknown(f.recovery(initial)))
        await model.submit(review)?.value
        XCTAssertEqual(model.outcome, .recoveryRequired)
        XCTAssertEqual(model.issue, .stale)
        await model.inspectRecovery()?.value
        XCTAssertNil(model.recovery)
        XCTAssertEqual(model.issue, .owner(.storage))
        XCTAssertEqual(model.attempt?.request, request)
        XCTAssertNil(model.prepare())
    }

    func testDeclinedExpiredWrongAttemptAndCancelledDecisionsDoNotSubmit() async throws {
        for expected in [DeveloperToolsIssue.declined, .expired, .stale, .owner(.cancelled)] {
            let f = try DeveloperFixture()
            let model = try await f.prepare()
            let review = try XCTUnwrap(model.review)
            switch expected {
            case .declined: f.controls.answer = .reject
            case .expired: f.controls.afterDecision = { f.clock.set(1_000) }
            case .stale: f.controls.foreignAnswer = true
            default: f.controls.cancelledDecision = true
            }
            await model.submit(review)?.value
            XCTAssertEqual(model.issue, expected)
            XCTAssertNil(model.attempt)
            let submitted = await f.owner.submissions
            XCTAssertTrue(submitted.isEmpty)
        }
    }

    func testLegacyTransportConsentIsExactAndSeparateFromSubmissionApproval() async throws {
        let f = try DeveloperFixture(secureServer: false)
        let model = try await f.prepare(mode: .server)
        let review = try XCTUnwrap(model.review)
        let consent = try XCTUnwrap(review.request.consent)
        XCTAssertEqual(consent.origin, f.origin)
        XCTAssertEqual(consent.request.operationID, review.request.context.operation.operationID)
        XCTAssertEqual(f.controls.disclosures, [.legacyTransport(f.origin)])
        let before = await f.owner.submissions
        XCTAssertTrue(before.isEmpty)
        try await f.owner.setSnapshot(f.operation(review.request, state: .running))
        await model.submit(review)?.value
        XCTAssertEqual(f.controls.disclosures, [.legacyTransport(f.origin), .server(f.origin)])
        let after = await f.owner.submissions
        XCTAssertEqual(after, [review.request])
    }

    func testProcessOrRouteChangesDuringReviewAreRejectedWithoutFallback() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare(mode: .server)
        let review = try XCTUnwrap(model.review)
        let gate = DeveloperToolsTestGate()
        f.controls.decisionGate = gate
        let task = try XCTUnwrap(model.submit(review))
        await gate.wait()
        f.controls.selection = try f.selection(process: f.process(pid: 350))
        await gate.release()
        await task.value
        XCTAssertEqual(model.issue, .wrongProcess)
        XCTAssertNil(model.attempt)
        XCTAssertEqual(model.mode, .server)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testFreshPrerequisiteRecheckStopsSubmissionAfterDeviceLocks() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        await f.owner.block(.deviceUnlocked)
        await model.submit(review)?.value
        XCTAssertEqual(model.issue, .owner(.unavailable))
        XCTAssertNil(model.attempt)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testSceneDepartureDetachesPendingHandoffAndPreservesOriginalAttempt() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let gate = DeveloperToolsTestGate()
        await f.owner.pauseSubmit(gate)
        let dispatch = try XCTUnwrap(model.submit(review))
        await gate.wait()
        model.disappear()
        await gate.release()
        await dispatch.value
        XCTAssertEqual(model.attempt?.request, review.request)
        XCTAssertEqual(model.outcome, .recoveryRequired)
        let cancelled = await f.owner.handoffCancelled
        let submitted = await f.owner.submissions
        XCTAssertFalse(cancelled)
        XCTAssertEqual(submitted, [review.request])
    }

    func testSceneDepartureDuringApprovalCannotDispatchOrAutoretry() async throws {
        let f = try DeveloperFixture()
        let model = try await f.prepare()
        let review = try XCTUnwrap(model.review)
        let gate = DeveloperToolsTestGate()
        f.controls.decisionGate = gate
        let pending = try XCTUnwrap(model.submit(review))
        await gate.wait()
        model.disappear()
        await gate.release()
        await pending.value
        XCTAssertNil(model.attempt)
        XCTAssertNil(model.review)
        let submitted = await f.owner.submissions
        XCTAssertTrue(submitted.isEmpty)
    }

    func testDeveloperImageReadbackChecksExactTargetAndPreservesLastGoodOnFailure() async throws {
        let f = try DeveloperFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        let plan = try f.imagePlan()
        await f.owner.setImage(plan)
        await model.inspectImage()?.value
        XCTAssertEqual(model.currentImage, plan)
        XCTAssertNil(model.currentOutcome)

        let foreign = try DeveloperFixture(deviceOrdinal: 14)
        try await f.owner.setImage(foreign.imagePlan())
        await model.inspectImage()?.value
        XCTAssertEqual(model.issue, .incompatibleImage)
        XCTAssertEqual(model.currentImage, plan)
        await f.owner.failImage()
        await model.inspectImage()?.value
        XCTAssertEqual(model.issue, .owner(.storage))
        XCTAssertEqual(model.currentImage, plan)
    }

    func testServerDiagnosticCopyUsesBoundedFactsAndExcludesPrivateInputs() async throws {
        let f = try DeveloperFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        model.select(.server)
        await model.inspectServer()?.value
        let summary = try XCTUnwrap(model.currentDiagnostic?.summary)
        XCTAssertTrue(summary.contains("HTTP status 200"))
        XCTAssertTrue(summary.contains("Reported version 1.2"))
        XCTAssertTrue(summary.contains("requires independent verification"))
        XCTAssertNil(model.currentOutcome)
        for sentinel in ["private-jit-server", "private-app", f.initial.scope.deviceID?.rawValue.uuidString ?? "UNKNOWN"] {
            XCTAssertFalse(summary.contains(sentinel))
            XCTAssertFalse(String(reflecting: model.currentDiagnostic).contains(sentinel))
        }
        await f.owner.spoofDiagnostic()
        await model.inspectServer()?.value
        XCTAssertEqual(model.issue, .stale)
        XCTAssertEqual(model.currentDiagnostic?.summary, summary)
        let query = try XCTUnwrap(model.currentDiagnostic?.query)
        XCTAssertThrowsError(try DeveloperServerDiagnostic(query: query, observedAt: f.clock.now(),
            status: 999, latencyMilliseconds: nil, version: nil))
        XCTAssertThrowsError(try DeveloperServerDiagnostic(query: query, observedAt: f.clock.now(),
            status: 200, latencyMilliseconds: nil, version: [1, 2, 3, 4, 5]))
    }

    func testNotificationPermissionIsReadOnlyAndNeverGrantsJIT() async throws {
        let f = try DeveloperFixture()
        let model = f.model()
        await model.appear(scene: f.sceneSource)?.value
        await model.inspectAlerts()?.value
        XCTAssertEqual(model.currentAlertsAllowed, true)
        XCTAssertNil(model.outcome)
        let requests = await f.owner.notificationRequests
        XCTAssertEqual(requests.map(\.mode), [.observeCurrent])
        let unsupported = await f.owner.forbiddenCalls
        XCTAssertEqual(unsupported, 0)
        model.disappear()
        XCTAssertNil(model.currentAlertsAllowed)
    }

    func testDeveloperConsentRequiresTheExactForegroundSceneAndTypedDisclosure() async throws {
        let f = try DeveloperFixture()
        let broker = SceneDecisionBroker(clock: f.clock)
        let origin = f.scene
        let other = IdentityDecisionScene(sceneID: ScenePresentationID(),
            registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1)
        let registered = await broker.registerScene(origin.sceneID, identity: origin.registration)
        let stream = try XCTUnwrap(registered)
        _ = await broker.registerScene(other.sceneID, identity: other.registration)
        await broker.setScene(origin.sceneID, identity: origin.registration, transitionSequence: 1, active: true)
        await broker.setScene(other.sceneID, identity: other.registration, transitionSequence: 1, active: true)
        let request = try DecisionRequest(id: f.ids.decision(), operationID: f.ids.operation(), attemptID: f.ids.attempt(),
            generations: f.initial.generations, deadline: .after(nanoseconds: 20_000_000_000, using: f.clock), choices: [.approve, .reject])
        let disclosure = DeveloperToolsDisclosure.server(f.origin)
        let waiting = Task {
            try await broker.requestDeveloperTools(request, disclosure: disclosure, scene: origin, validity: IdentityDecisionValidity())
        }
        defer { waiting.cancel() }
        for await event in stream {
            guard case .assignment(let value?) = event else { continue }
            XCTAssertEqual(value.sceneID, origin.sceneID)
            XCTAssertEqual(value.developerToolsDisclosure, disclosure)
            XCTAssertFalse(String(reflecting: value).contains("private-jit-server"))
            let answer = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                        generations: request.generations, choice: .approve)
            let spoofed = SceneDecisionAssignment(request: request, sceneID: other.sceneID, registration: other.registration,
                                                  presentationID: value.presentationID, developerToolsDisclosure: disclosure)
            do {
                try await broker.submitAnswer(spoofed, answer: answer)
                XCTFail("Another scene must not approve this request.")
            } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            try await broker.submitAnswer(value, answer: answer)
            let returned = try await waiting.value
            XCTAssertEqual(returned, answer)
            break
        }
        await broker.unregisterScene(origin.sceneID, stoppedAt: 1)
        await broker.unregisterScene(other.sceneID, stoppedAt: 1)
    }

    #if os(iOS)
    func testDeveloperToolsRendersInTheApplicationHost() throws {
        let f = try DeveloperFixture()
        let controller = UIHostingController(rootView: DeveloperToolsView(model: f.model(), scene: f.sceneSource))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(controller.isViewLoaded)
        XCTAssertNotNil(controller.view)
    }
    #endif
}

@MainActor
private final class DeveloperFixtureControls {
    var selection: DeveloperToolSelection?
    var answer: DecisionChoice = .approve
    var foreignAnswer = false
    var cancelledDecision = false
    var decisionGate: DeveloperToolsTestGate?
    var afterDecision: (() -> Void)?
    var disclosures: [DeveloperToolsDisclosure] = []
}

@MainActor
private struct DeveloperFixture {
    let ids = DeterministicTestIdentifiers(namespace: 26)
    let clock = DeveloperFixtureClock()
    let controls = DeveloperFixtureControls()
    let initial: DeveloperToolSelection
    let origin: JITServerOrigin
    let owner: DeveloperToolsTestOwner
    let scene = IdentityDecisionScene(sceneID: ScenePresentationID(), registration: SceneRegistrationIdentity(generation: 1),
                                      activitySequence: 1)
    let wall = Date(timeIntervalSince1970: 1_700_000_026)
    var sceneSource: @MainActor @Sendable () -> IdentityDecisionScene? {
        let scene = scene
        return { scene }
    }

    init(deviceOrdinal: UInt32 = 1, protocolKind: PairingProtocol = .remotePairing, secureServer: Bool = true) throws {
        let key = InstalledApplicationKey(deviceID: ids.device(deviceOrdinal), effectiveBundleID: EffectiveBundleID("com.example.private-app"))
        let application = InstalledApplicationRevisionBinding(installedApplicationID: InstalledAppID(ids.observation(2).rawValue),
            key: key, revision: try InstalledApplicationRevision(rawValue: 3))
        let scope = try Scope(installationID: ids.installation(), accountID: ids.account(), deviceID: key.deviceID, appID: .installed(key))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), device: DeviceGeneration(rawValue: 2))
        let process = try Self.process(application, generation: 1, deviceGeneration: DeviceGeneration(rawValue: 2), pid: 340)
        let url = try XCTUnwrap(URL(string: secureServer ? "https://private-jit-server.example.test" : "http://private-jit-server.example.test"))
        origin = try JITServerOrigin(url)
        let notification = try NotificationContext(scope: scope, generations: generations, notificationGeneration: NotificationGeneration(rawValue: 1))
        initial = try DeveloperToolSelection(scope: scope, configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations, deadline: DeveloperToolsTestOwner.deadline, application: application,
            process: process, protocolKind: protocolKind,
            services: [ServiceGenerationReference(serviceID: DeviceServiceID("test-service"), generation: ServiceGeneration(rawValue: 1))],
            server: origin, notificationContext: notification)
        controls.selection = initial
        owner = DeveloperToolsTestOwner(ids: ids, clock: clock)
    }

    func selection(process: JITProcessIdentity?) throws -> DeveloperToolSelection {
        try selection(process: process, server: origin)
    }

    func selection(process: JITProcessIdentity?, server: JITServerOrigin?) throws -> DeveloperToolSelection {
        try DeveloperToolSelection(scope: initial.scope, configurationRevision: initial.configurationRevision,
            generations: initial.generations, deadline: initial.deadline, application: initial.application, process: process,
            protocolKind: initial.protocolKind, services: initial.services, server: server, notificationContext: initial.notificationContext)
    }

    func process(pid: UInt32, generation: UInt64 = 1) throws -> JITProcessIdentity {
        try Self.process(initial.application, generation: generation, deviceGeneration: XCTUnwrap(initial.generations.device), pid: pid)
    }

    private static func process(_ binding: InstalledApplicationRevisionBinding, generation: UInt64,
                                deviceGeneration: DeviceGeneration, pid: UInt32) throws -> JITProcessIdentity {
        let ids = DeterministicTestIdentifiers(namespace: 26)
        return try JITProcessIdentity(deviceID: binding.key.deviceID, application: binding,
            snapshot: ProcessSnapshot(bundleID: binding.key.effectiveBundleID, processID: pid,
                                      generation: deviceGeneration, evidence: RedactedEvidence(level: .independentlyObserved)),
            processStartObservationID: ids.observation(pid), processGeneration: JITProcessGeneration(rawValue: generation))
    }

    func model(resuming: DeveloperToolAttempt? = nil) -> DeveloperToolsModel {
        let controls = controls
        let owner = owner
        let access = DeveloperToolsAccess(tools: owner, notifications: owner, clock: clock, currentSelection: { controls.selection },
            capabilityRequest: { try await owner.capability($0, $1) }, imageTarget: { try await owner.imageTarget($0) },
            serverDiagnostic: { try await owner.diagnostics($0) }, sessionBinding: { await owner.sessionBinding($0) })
        return DeveloperToolsModel(access: access, decide: { request, disclosure, _, validity in
            controls.disclosures.append(disclosure)
            if let gate = controls.decisionGate { await gate.pause() }
            controls.afterDecision?()
            if !validity.isCurrent || controls.cancelledDecision { throw CancellationError() }
            return DecisionAnswer(requestID: request.id, operationID: request.operationID,
                attemptID: controls.foreignAnswer ? AttemptID(rawValue: UUID()) : request.attemptID,
                generations: request.generations, choice: controls.answer)
        }, resuming: resuming)
    }

    func prepare(mode: DeveloperToolMode = .direct) async throws -> DeveloperToolsModel {
        let model = model()
        await model.appear(scene: sceneSource)?.value
        model.select(mode)
        let work = try XCTUnwrap(model.prepare())
        await work.value
        XCTAssertNotNil(model.review)
        return model
    }

    func operation(_ request: JITRequest, state: OperationState, revision: UInt64 = 10) throws -> OperationSnapshot {
        let context = request.context
        let frozen = try FrozenContext(operationID: context.operation.operationID, scope: context.scope,
            configurationRevision: initial.configurationRevision, generations: context.generations,
            deadline: OperationDeadline(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: XCTUnwrap(request.requestID),
            version: OperationPlanVersion(revision: 1, digest: DeterministicOperationFixture.digest(26)), deadline: context.deadline)
        let effectID = ids.effect(3)
        let subjects: [EvidenceSubjectID] = [.installedApplication(request.application.key), .device(request.deviceID)]
        let intent = OperationEffectIntent(operationID: plan.operationID, effectID: effectID,
            attemptID: context.operation.attemptID, planVersion: plan.version, kind: .jitMutation, scope: context.scope,
            generations: context.generations, subjectIDs: subjects, deadline: context.deadline, requiresObservation: true)
        let evidence = RedactedEvidence(level: .independentlyObserved)
        var effects: [OperationEffect] = []
        if state == .succeeded {
            let receipt = EffectReceipt(operationID: plan.operationID, effectID: effectID, scope: context.scope,
                generations: context.generations, subjectIDs: subjects, recordedAt: wall, certainty: .confirmed, evidence: evidence)
            let observation = Observation(id: ids.observation(3), operationID: plan.operationID, effectID: effectID,
                scope: context.scope, generations: context.generations, subjectIDs: subjects, observedAt: wall, evidence: evidence)
            try effects.append(OperationEffect(restoring: intent, status: .observed, certainty: .confirmed,
                                               receipt: receipt, observation: observation))
        } else if state == .recoveryRequired {
            try effects.append(OperationEffect(restoring: intent, status: .unknown, certainty: .unknown, receipt: nil, observation: nil))
        }
        let completion = state == .succeeded ? OperationCommitReceipt(operationID: plan.operationID,
            attemptID: context.operation.attemptID, planVersion: plan.version, observedEffectIDs: [effectID],
            outcomeDigest: plan.version.digest, committedAt: wall) : nil
        let sequence = EventSequence(rawValue: revision)
        return try OperationSnapshot(restoring: plan, attemptID: context.operation.attemptID, revision: sequence,
            state: state, phase: .jit, progress: OperationProgress(completedUnits: 1, totalUnits: 2, sequence: sequence),
            effects: effects, cancellationRequested: false, failure: nil, completion: completion, waitingPrerequisite: nil,
            recoveryReason: state == .recoveryRequired ? .effectOutcomeUnknown : nil, executionMode: .normal, retryOf: nil)
    }

    func recovery(_ snapshot: OperationSnapshot) throws -> RecoveryPlan {
        try RecoveryPlan(id: ids.observation(41).rawValue, snapshot: snapshot, currentScope: snapshot.scope,
            currentGenerations: snapshot.generations, action: .reconcileEffects, effectIDs: Set(snapshot.effects.map(\.intent.effectID)),
            expiresAt: snapshot.plan.deadline, issuedAt: clock.now())
    }

    func binding(_ request: JITRequest, generation: UInt64 = 1) -> DeveloperToolSessionBinding {
        DeveloperToolSessionBinding(operation: request.context.operation, scope: request.context.scope,
            generations: request.context.generations, id: JITSessionID(ids.observation(19).rawValue),
            generation: JITSessionGeneration(rawValue: generation))
    }

    func attest(_ request: JITRequest, snapshot: OperationSnapshot, state: JITObservationState,
                observedAt: UInt64 = 100, observationID: UUID? = nil) async throws {
        let binding = binding(request)
        let observation = try JITObservation(sessionID: observationID.map { JITSessionID($0) } ?? binding.id,
            sessionGeneration: binding.generation, request: request, serviceGenerations: request.requiredServices,
            state: state, observedAt: MonotonicInstant(uptimeNanoseconds: observedAt), expiresAt: MonotonicInstant(uptimeNanoseconds: 500))
        await owner.setSnapshot(snapshot)
        await owner.setBinding(binding)
        await owner.setObservation(observation)
    }

    func imagePlan() throws -> DeveloperImagePlan {
        let target = try DeveloperToolsTestOwner.makeImageTarget(initial, ids: ids)
        let context = target.capabilityRequest.context
        let url = try XCTUnwrap(URL(string: "https://images.example.test/test.dmg"))
        let source = AcquisitionSource.remote(url)
        let image = try artifact("developer-image", ordinal: 51)
        let cache = try artifact("developer-trustcache", ordinal: 52)
        let manifest = try artifact("developer-manifest", ordinal: 53)
        let digest = image.digest.digest
        let origin = try DeveloperImageOrigin(source: source,
            evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest),
            expectedDigest: image.digest)
        let acquisition = try AcquisitionSpec(download: DownloadIdentity(downloadID: DownloadID(ids.observation(61).rawValue),
            requestFingerprint: DownloadRequestFingerprint(digest: DeterministicOperationFixture.digest(62))),
            operation: context.operation, scope: context.scope, generations: context.generations, source: source,
            expectedDigest: image.digest, expectedByteCount: image.reference.byteCount, deadline: context.deadline)
        return try DeveloperImagePlan(target: target, acquisition: acquisition, origin: origin, image: image, trustcache: cache,
            manifest: manifest, operatingSystemBuild: target.operatingSystemBuild, architecture: target.architecture,
            personalization: target.personalization)
    }

    private func artifact(_ kind: String, ordinal: UInt8) throws -> DeveloperImageArtifact {
        let digest = try ArtifactContentDigest(digest: DeterministicOperationFixture.digest(ordinal))
        let reference = try ArtifactRef(id: ArtifactID(digest: digest, kind: ArtifactKindID(kind)),
            byteCount: 128, storageReferenceID: ids.observation(UInt32(ordinal)).rawValue)
        let dimensions = VerificationDimension.allCases
        let policy = try VerificationPolicy(revision: 1, requiredDimensions: Set(dimensions))
        let findings = try dimensions.map { dimension in
            try VerificationFinding(dimension: dimension, status: .passed, evidence: RedactedEvidence(level: .cryptographicallyVerified))
        }
        return try DeveloperImageArtifact(reference: reference,
            verification: VerificationReport(artifact: reference, policy: policy, findings: findings))
    }
}

private final class DeveloperFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 100)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: UInt64) { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: value) } }
}

private actor DeveloperToolsTestGate {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { parked in
            self.parked = parked
            entered = true
            waiter?.resume()
            waiter = nil
        }
    }

    func wait() async {
        if !entered { await withCheckedContinuation { waiter = $0 } }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}

private actor DeveloperToolsTestOwner: DeveloperToolsPort, NotificationsPort {
    static let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
    let ids: DeterministicTestIdentifiers
    let clock: DeveloperFixtureClock
    private var blocked: DeveloperPrerequisiteKind?
    private var capabilityStatus: CapabilityStatus?
    private var futureEvidence = false
    private var substitute: JITRequest?
    private var published: OperationSnapshot?
    private var observed: JITObservation?
    private var binding: DeveloperToolSessionBinding?
    private var recovery: RecoveryPlan?
    private var image: DeveloperImagePlan?
    private var imageUnavailable = false
    private var submissionFails = false
    private var swapDiagnostic = false
    private var sessionGate: DeveloperToolsTestGate?
    private var submitGate: DeveloperToolsTestGate?
    private(set) var submissions: [JITRequest] = []
    private(set) var plans = 0
    private(set) var reconciliations: [OperationID] = []
    private(set) var notificationRequests: [AuthorizationRequest] = []
    private(set) var forbiddenCalls = 0
    private(set) var handoffCancelled = false

    init(ids: DeterministicTestIdentifiers, clock: DeveloperFixtureClock) { self.ids = ids; self.clock = clock }

    func block(_ kind: DeveloperPrerequisiteKind) { blocked = kind }
    func setCapabilityStatus(_ value: CapabilityStatus) { capabilityStatus = value }
    func futureCapability() { futureEvidence = true }
    func substitutePrerequisites(for request: JITRequest) { substitute = request }
    func failSubmission() { submissionFails = true }
    func failImage() { imageUnavailable = true }
    func spoofDiagnostic() { swapDiagnostic = true }
    func setBinding(_ value: DeveloperToolSessionBinding) { binding = value }
    func clearBinding() { binding = nil }
    func setSnapshot(_ value: OperationSnapshot) { published = value }
    func setRecovery(_ value: RecoveryPlan) { recovery = value }
    func setObservation(_ value: JITObservation) { observed = value }
    func setImage(_ value: DeveloperImagePlan) { image = value }
    func pauseSession(_ gate: DeveloperToolsTestGate) { sessionGate = gate }
    func pauseSubmit(_ gate: DeveloperToolsTestGate) { submitGate = gate }

    func capability(_ selection: DeveloperToolSelection, _ path: JITExecutionPath) throws -> CapabilityRequest {
        plans += 1
        return try makeCapability(selection, path: path, ordinal: UInt32(plans))
    }

    func exampleRequest(_ selection: DeveloperToolSelection, path: JITExecutionPath, ordinal: UInt32 = 1) throws -> JITRequest {
        let capability = try makeCapability(selection, path: path, ordinal: ordinal)
        return try JITRequest(context: capability.context, application: selection.application, process: XCTUnwrap(selection.process),
            protocolKind: selection.protocolKind, executionPath: path, interactionPolicy: .foreground,
            capabilityRequest: capability, requiredServices: selection.services)
    }

    private func makeCapability(_ selection: DeveloperToolSelection, path: JITExecutionPath, ordinal: UInt32) throws -> CapabilityRequest {
        let capability: DeviceCapability
        switch (path, selection.protocolKind) {
        case (.direct, .lockdown): capability = .debugLaunch
        case (.direct, .remotePairing): capability = .debugAttach
        case (.server, _): capability = .processQuery
        }
        return try Self.capability(selection, ids: ids, kind: capability, ordinal: ordinal)
    }

    static func capability(_ selection: DeveloperToolSelection, ids: DeterministicTestIdentifiers,
                           kind: DeviceCapability, ordinal: UInt32) throws -> CapabilityRequest {
        let context = DeviceRequestContext(operation: OperationIdentity(operationID: ids.operation(ordinal),
            attemptID: ids.attempt(ordinal), requestID: ids.request(ordinal)), scope: selection.scope,
            generations: selection.generations, deadline: selection.deadline)
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "synthetic-device", revision: "1"),
            artifactDigest: DeterministicOperationFixture.digest(28), osBuild: "23A100", deviceFamily: "SyntheticPhone",
            protocolKind: selection.protocolKind, route: .usb, service: DeviceServiceID("test-service"), featureVariant: kind.rawValue)
        return try CapabilityRequest(target: selection.application.key.deviceID, capability: kind, key: key, context: context)
    }

    func prerequisites(_ incoming: JITRequest) async throws -> DeveloperPrerequisites {
        let request = substitute ?? incoming
        let expiry = MonotonicInstant(uptimeNanoseconds: 500)
        let now = clock.now()
        let capability = try CapabilitySnapshot(target: request.deviceID, capability: request.capabilityRequest.capability,
            key: request.capabilityRequest.key, status: capabilityStatus ?? .qualified(ids.observation()),
            generations: request.context.generations, observedAt: futureEvidence ? now.advanced(byNanoseconds: 5) : now, expiresAt: expiry)
        var facts: [DeveloperPrerequisiteFact] = []
        func append(_ kind: DeveloperPrerequisiteKind, process: JITProcessIdentity? = nil,
                    service: ServiceGenerationReference? = nil) throws {
            try facts.append(DeveloperPrerequisiteFact(kind: kind, state: blocked == kind ? .notSatisfied : .satisfied,
                observationID: ids.observation(UInt32(facts.count + 1)), evidence: RedactedEvidence(level: .independentlyObserved),
                generations: request.context.generations, process: process, service: service, observedAt: now, expiresAt: expiry))
        }
        try append(.deviceUnlocked)
        try append(.developerModeEnabled)
        try append(.applicationRunning, process: request.process)
        try append(.compatibleDeveloperImage)
        try append(.trustcacheAvailable)
        try append(.manifestAvailable)
        for service in request.requiredServices { try append(.requiredService(service.serviceID), service: service) }
        return try DeveloperPrerequisites(request: request, capability: capability, facts: facts)
    }

    func imageTarget(_ selection: DeveloperToolSelection) throws -> DeveloperTarget {
        try Self.makeImageTarget(selection, ids: ids)
    }

    static func makeImageTarget(_ selection: DeveloperToolSelection, ids: DeterministicTestIdentifiers) throws -> DeveloperTarget {
        let capability = try capability(selection, ids: ids, kind: .developerImageQuery, ordinal: 61)
        let peer = try PairingPeerBinding(deviceID: capability.target, protocolKind: selection.protocolKind,
            liveIdentifier: DevicePeerIdentifier("SYNTHETIC-DEVELOPER-DEVICE"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: DeterministicOperationFixture.digest(29)))
        let identity = try DeviceIdentitySnapshot(peer: peer, model: "Synthetic phone", productType: "Synthetic1,1",
            operatingSystemBuild: capability.key.osBuild, evidence: RedactedEvidence(level: .cryptographicallyVerified))
        return try DeveloperTarget(identity: identity, architecture: DeveloperArchitecture("arm64e"),
                                   personalization: .required, capabilityRequest: capability)
    }

    func diagnostics(_ request: DeveloperServerDiagnosticQuery) throws -> DeveloperServerDiagnostic {
        let value = swapDiagnostic ? DeveloperServerDiagnosticQuery(id: ids.request(7), selection: request.selection,
                                                                     origin: request.origin) : request
        return try DeveloperServerDiagnostic(query: value, observedAt: clock.now(), status: 200, latencyMilliseconds: 10, version: [1, 2])
    }

    func prepareImage(_ target: DeveloperTarget) async throws -> DeveloperImagePlan {
        guard !imageUnavailable, let image else { throw Self.failure(.persistenceFailure) }
        return image
    }

    func submit(_ request: JITRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        guard request.requestID == idempotencyKey else { throw Self.failure(.staleGeneration) }
        submissions.append(request)
        if let gate = submitGate { submitGate = nil; await gate.pause() }
        handoffCancelled = Task.isCancelled
        if submissionFails { throw Self.failure(.unknownOutcome) }
        return OperationHandle(operationID: request.context.operation.operationID, cursor: EventSequence(rawValue: 10))
    }

    func sessionBinding(_ identity: OperationIdentity) -> DeveloperToolSessionBinding? { binding }

    func session(_ id: JITSessionID) async throws -> JITObservation {
        if let gate = sessionGate { sessionGate = nil; await gate.pause() }
        guard let observed else { throw Self.failure(.persistenceFailure) }
        return observed
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        guard let published else { throw Self.failure(.persistenceFailure) }
        return published
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        throw forbidden()
    }
    func cancel(_ id: OperationID) async throws -> CancelDisposition { throw forbidden() }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        reconciliations.append(id)
        guard let recovery else { throw Self.failure(.persistenceFailure) }
        return recovery
    }

    func authorization(_ request: AuthorizationRequest) async throws -> AuthorizationObservation {
        notificationRequests.append(request)
        return try AuthorizationObservation(requestID: request.requestID, context: request.context, status: .authorized,
            permissions: [.alert], observedAt: clock.now(), evidence: RedactedEvidence(level: .independentlyObserved))
    }

    func apply(_ event: NotificationEvent) async throws -> NotificationScheduleReceipt { throw forbidden() }
    func reconcile(_ desired: NotificationProjection) async throws -> NotificationScheduleReceipt { throw forbidden() }
    func cancel(_ ids: Set<NotificationID>) async throws { throw forbidden() }

    private func forbidden() -> Failure { forbiddenCalls += 1; return Self.failure(.invariantViolation) }
    private static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(domain: .application, code: code, phase: .observing,
            retry: .never, effectCertainty: code == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none))
    }
}
