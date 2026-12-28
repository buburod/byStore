import Foundation
import XCTest
import ByStoreDomain
@testable import ByStore

@MainActor
final class BSTAPP0010Tests: XCTestCase {
    private let link = "bystore://install?url=https%3A%2F%2Fdownloads.example.invalid%2Fsample.ipa"

    func testExactURLDecodingAndCanonicalDuplicateIdentity() throws {
        let source = try DeepLinkInstallSource(
            "BYSTORE://INSTALL?URL=HTTPS%3A%2F%2FDownloads.Example.Invalid%3A443%2Fsample.ipa%3Fkey%3Ddemo%2526private"
        )
        XCTAssertEqual(source.url.absoluteString, "https://downloads.example.invalid/sample.ipa?key=demo%26private")
        XCTAssertEqual(source.origin, "https://downloads.example.invalid")
        let same = try DeepLinkInstallSource("bystore://install?url=https://downloads.example.invalid/sample.ipa%3Fkey%3Ddemo%2526private")
        XCTAssertEqual(same.fingerprint, source.fingerprint)
        XCTAssertNotEqual(try DeepLinkInstallSource(link).fingerprint, source.fingerprint)
        XCTAssertFalse(String(describing: source).contains("private"))
        XCTAssertFalse(String(reflecting: source).contains("downloads.example"))
    }

    func testMalformedRoutesAndUnsafeEndpointsFailBeforeAnyOwnerCall() {
        let malformed = [
            "sidestore://install?url=https://example.invalid/app.ipa",
            "bystore://source?url=https://example.invalid/app.ipa",
            "bystore://pairing?url=https://example.invalid/app.ipa",
            "bystore://install/app?url=https://example.invalid/app.ipa",
            "bystore://user@install?url=https://example.invalid/app.ipa",
            "bystore://install:81?url=https://example.invalid/app.ipa",
            "bystore://install:?url=https://example.invalid/app.ipa",
            "bystore://install?url=https://example.invalid/a&URL=https://example.invalid/b",
            "bystore://install?url=https://example.invalid/a&nonce=foreign",
            "bystore://install?url=https://example.invalid/a#fragment",
            "bystore://install?url=https://example.invalid/a%23fragment",
            "bystore://install?url=https://private-token@example.invalid/app.ipa",
            "bystore://install?url=https://example.invalid:65536/app.ipa",
            "bystore://install?url=https://example.invalid:/app.ipa",
            "bystore://install?url=https://[:::]/app.ipa",
            "bystore://install?url=https://example.invalid/%250Aapp.ipa",
            "bystore://install?url=https://example.invalid/%255capp.ipa",
            "bystore://install?url=https://example.invalid/%ZZ",
            "bystore://install?url=https%253A%252F%252Fexample.invalid%252Fapp.ipa",
            "bystore://install?url=//example.invalid/app.ipa",
            "bystore://install?url=file:///private/app.ipa",
            "bystore://install?url=javascript:alert(1)",
            "bystore://install?url=https://",
            "bystore://install?url=", "bystore://install?url",
            "bystore://install?url=https://example.invalid/" + String(repeating: "a", count: 8192),
        ]
        for raw in malformed {
            XCTAssertThrowsError(try DeepLinkInstallSource(raw)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: $0).contains("private-token"))
            }
        }
    }

    func testTwoSeparateConsentsBindInspectedTargetAndOneOwnerSubmission() async throws {
        let owner = try DeepLinkOwnerFixture()
        let flow = makeFlow(owner)
        let scene = origin()
        let route = try flow.stage(link, in: scene.sceneID)
        let result = try await flow.route(route, interaction: .foreground, presentation: .init(scene: scene),
                                          decide: choices(owner))
        let id = owner.ids.operation()
        XCTAssertEqual(result, .operationNavigation(id))
        let effects = await owner.events
        XCTAssertEqual(effects, ["downloadPrompt", "acquire", "inspect", "prepare", "installPrompt", "submit", "release"])
        let approved = await owner.submitted
        let plan = try XCTUnwrap(approved)
        XCTAssertEqual(plan.selection.selectedApplications, [.imported(artifactID: owner.artifact.id,
            manifestID: owner.manifest.id, originalBundleID: owner.manifest.originalMainBundleID)])
        XCTAssertEqual(plan.selection.scope, owner.context.scope)
        XCTAssertEqual(plan.approvals.count, 1)
        XCTAssertEqual(plan.approvals.first?.request.operationID, id)
        XCTAssertEqual(plan.approvals.first?.answer.choice, .approve)
        XCTAssertEqual(flow.progress(id), .submitted)
        await expectFailure(.staleGeneration) {
            try await flow.route(route, interaction: .foreground, presentation: .init(scene: scene), decide: choices(owner))
        }
        let repeatInAnotherScene = try await run(flow, decide: choices(owner))
        XCTAssertEqual(repeatInAnotherScene, result)
        let finalEffects = await owner.events
        XCTAssertEqual(finalEffects, effects)
    }

    func testHeadlessForeignSceneAndForgedNonceDoNotConsumeTheLegitimateRequest() async throws {
        let owner = try DeepLinkOwnerFixture()
        let flow = makeFlow(owner)
        let scene = origin()
        let input = try flow.stage(link, in: scene.sceneID)
        await expectFailure(.unavailable) {
            try await flow.route(input, interaction: .backgroundReadOnly, presentation: .init(scene: scene), decide: choices(owner))
        }
        await expectFailure(.staleGeneration) {
            try await flow.route(input, interaction: .foreground, presentation: .init(scene: origin()), decide: choices(owner))
        }
        let forged = UntrustedRoute(host: .install, actionReference: input.actionReference, nonce: RouteNonce(id: UUID()))
        await expectFailure(.staleGeneration) {
            try await flow.route(forged, interaction: .foreground, presentation: .init(scene: scene), decide: choices(owner))
        }
        let before = await owner.events
        XCTAssertTrue(before.isEmpty)
        let result = try await flow.route(input, interaction: .foreground, presentation: .init(scene: scene), decide: choices(owner))
        XCTAssertEqual(result, .operationNavigation(owner.ids.operation()))
    }

    func testDecliningDownloadOrInstallationHasNoUnapprovedEffect() async throws {
        let owner = try DeepLinkOwnerFixture()
        await expectFailure(.userRejected) {
            try await run(makeFlow(owner), decide: choices(owner, download: .reject))
        }
        let declinedDownload = await owner.events
        XCTAssertEqual(declinedDownload, ["downloadPrompt"])
        await expectFailure(.userRejected) {
            try await run(makeFlow(owner), decide: choices(owner, install: .reject))
        }
        let declinedInstall = await owner.events
        XCTAssertEqual(declinedInstall, ["downloadPrompt", "downloadPrompt", "acquire", "inspect", "prepare", "installPrompt", "release"])
    }

    func testHTTPRequiresOwnerAdmissionAndExactExplicitOriginConsent() async throws {
        let raw = "bystore://install?url=http://downloads.example.invalid:8080/a.ipa"
        let denied = try DeepLinkOwnerFixture()
        await expectFailure(.unavailable) {
            try await run(makeFlow(denied), raw: raw, decide: choices(denied))
        }
        let none = await denied.events
        XCTAssertTrue(none.isEmpty)
        let allowed = try DeepLinkOwnerFixture(allowsHTTP: true)
        await expectFailure(.userRejected) {
            try await run(makeFlow(allowed), raw: raw, decide: choices(allowed, download: .reject))
        }
        let noFetch = await allowed.lastAcquisition
        XCTAssertNil(noFetch)
        _ = try await run(makeFlow(allowed), raw: raw, decide: choices(allowed))
        let consent = await allowed.httpConsent
        XCTAssertEqual(consent?.origin, "http://downloads.example.invalid:8080")
        XCTAssertEqual(consent?.scope, allowed.context.scope)
        XCTAssertEqual(consent?.generations, allowed.context.generations)
    }

    func testForeignLeasesManifestsAndProvisioningTargetsAreRejected() async throws {
        let cases: [(DeepLinkOwnerFixture.Fault, FailureCode, [String])] = [
            (.foreignLease, .staleGeneration, ["downloadPrompt", "acquire"]),
            (.foreignManifest, .integrityFailure, ["downloadPrompt", "acquire", "inspect", "release"]),
            (.foreignProvisioningTarget, .integrityFailure, ["downloadPrompt", "acquire", "inspect", "prepare", "release"]),
            (.inspectionStorageFailure, .persistenceFailure, ["downloadPrompt", "acquire", "inspect", "release"]),
            (.unclassifiedInspectionFailure, .unavailable, ["downloadPrompt", "acquire", "inspect", "release"]),
        ]
        for (fault, code, expected) in cases {
            let owner = try DeepLinkOwnerFixture(fault: fault)
            let failure = await expectFailure(code) { try await run(makeFlow(owner), decide: choices(owner)) }
            XCTAssertFalse(String(reflecting: failure).contains("private-archive-query-sentinel"))
            let effects = await owner.events
            XCTAssertEqual(effects, expected)
        }
    }

    func testDuplicateDuringConsentAndLateAnswerAfterSceneRetirement() async throws {
        let owner = try DeepLinkOwnerFixture()
        let flow = makeFlow(owner)
        let scene = origin()
        let input = try flow.stage(link, in: scene.sceneID)
        let presentation = DeepLinkInstallation.Presentation(scene: scene)
        let gate = DeepLinkChoiceGate()
        let task = Task {
            try await flow.route(input, interaction: .foreground, presentation: presentation) { request, _, _, _ in
                await gate.answer(request)
            }
        }
        await gate.waitForPrompt()
        await expectFailure(.unavailable) { try await run(flow, decide: choices(owner)) }
        presentation.validity.invalidate()
        await gate.approve()
        await expectFailure(.cancelled) { try await task.value }
        let effects = await owner.events
        XCTAssertTrue(effects.isEmpty)
    }

    func testChangedRevisionAfterConsentAndWrongAttemptCannotStartDownload() async throws {
        let stale = try DeepLinkOwnerFixture()
        await expectFailure(.staleGeneration) {
            try await run(makeFlow(stale)) { request, _, _, _ in
                await stale.advanceRevision()
                return Self.answer(request, choice: .approve)
            }
        }
        let staleEffects = await stale.events
        XCTAssertTrue(staleEffects.isEmpty)
        let wrongAttempt = try DeepLinkOwnerFixture()
        await expectFailure(.staleGeneration) {
            try await run(makeFlow(wrongAttempt)) { request, _, _, _ in
                DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: wrongAttempt.ids.attempt(99),
                               generations: request.generations, choice: .approve)
            }
        }
        let wrongAttemptEffects = await wrongAttempt.events
        XCTAssertTrue(wrongAttemptEffects.isEmpty)
    }

    func testExpiredIngressAndExpiredInstallApprovalDoNotSubmit() async throws {
        let owner = try DeepLinkOwnerFixture()
        let clock = DeepLinkTestClock(owner.clock.now())
        let flow = DeepLinkInstallation(owners: owner.ports, clock: clock, lifetime: 100)
        let scene = origin()
        let input = try flow.stage(link, in: scene.sceneID)
        clock.advance(100)
        await expectFailure(.deadlineExceeded) {
            try await flow.route(input, interaction: .foreground, presentation: .init(scene: scene), decide: choices(owner))
        }
        await expectFailure(.deadlineExceeded) {
            try await run(flow) { request, disclosure, _, _ in
                if case .install = disclosure { clock.advance(100) }
                return Self.answer(request, choice: .approve)
            }
        }
        let effects = await owner.events
        XCTAssertEqual(effects, ["acquire", "inspect", "prepare", "release"])
    }

    func testSettledLinkCanStartAnotherExplicitInstallAfterSixtyFourOperations() async throws {
        let owner = try DeepLinkOwnerFixture()
        let flow = makeFlow(owner)
        for index in 1...65 {
            let id = owner.ids.operation(UInt32(index))
            let result = try await run(flow, decide: choices(owner))
            guard result == .operationNavigation(id) else {
                return XCTFail("Expected a distinct owner operation after the previous outcome was settled")
            }
            try await owner.settleCancellation()
            let status = try await flow.refresh(id)
            XCTAssertEqual(status, .observed(.cancelled))
        }
        let events = await owner.events
        XCTAssertEqual(events.filter { $0 == "downloadPrompt" }.count, 65)
        XCTAssertEqual(events.filter { $0 == "installPrompt" }.count, 65)
        XCTAssertEqual(events.filter { $0 == "submit" }.count, 65)
    }

    func testSameInstallAuthorityWithRootSlashUsesTheSameSourceIdentity() throws {
        let ordinary = try DeepLinkInstallSource(link)
        let rootPath = try DeepLinkInstallSource(
            "bystore://install/?url=https%3A%2F%2Fdownloads.example.invalid%2Fsample.ipa"
        )
        XCTAssertEqual(rootPath, ordinary)
    }

    func testUnknownSubmissionRetainsOriginalOperationAcrossDuplicateAndNewComposition() async throws {
        let owner = try DeepLinkOwnerFixture(fault: .unknownSubmit)
        let flow = makeFlow(owner)
        let original = owner.ids.operation()
        let error = await expectFailure(.unknownOutcome) { try await run(flow, decide: choices(owner)) }
        XCTAssertEqual(error?.operationID, original)
        XCTAssertEqual(error?.attemptID, owner.ids.attempt())
        XCTAssertEqual(error?.scope, owner.context.scope)
        XCTAssertEqual(flow.progress(original), .recoveryRequired)
        let refresh = try await flow.refresh(original)
        XCTAssertEqual(refresh, .recoveryRequired)
        let stillOriginal = try await run(flow, decide: choices(owner))
        XCTAssertEqual(stillOriginal, .operationNavigation(original))
        let restarted = makeFlow(owner)
        let afterRestart = try await run(restarted, decide: choices(owner))
        XCTAssertEqual(afterRestart, .operationNavigation(original))
        let effects = await owner.events
        XCTAssertEqual(effects, ["downloadPrompt", "acquire", "inspect", "prepare", "installPrompt", "submit", "snapshot", "reconcile"])
    }

    func testForeignHandleBecomesUnknownAndReattachesOnlyToOriginalOperation() async throws {
        let owner = try DeepLinkOwnerFixture(fault: .foreignHandle)
        let flow = makeFlow(owner)
        let failure = await expectFailure(.unknownOutcome) { try await run(flow, decide: choices(owner)) }
        XCTAssertEqual(failure?.operationID, owner.ids.operation())
        let result = try await run(flow, decide: choices(owner))
        XCTAssertEqual(result, .operationNavigation(owner.ids.operation()))
        let effects = await owner.events
        XCTAssertEqual(effects.filter { $0 == "submit" }.count, 1)
        XCTAssertFalse(effects.contains("release"))
    }

    func testSceneRouterBindsBothPromptsToTheRegisteredSceneAndNavigatesToOwnerReceipt() async throws {
        let owner = try DeepLinkOwnerFixture()
        let flow = makeFlow(owner)
        let broker = DeepLinkRouterBroker()
        let router = SceneRouter(sceneID: ScenePresentationID(), appShell: DeepLinkRouterShell(), broker: broker, installation: flow)
        await router.start(phase: .active)
        let input = try flow.stage(link, in: router.sceneID)
        let result = await router.route(input)
        XCTAssertEqual(result, .operationNavigation(owner.ids.operation()))
        XCTAssertEqual(router.activeRoute?.destination, .operation(owner.ids.operation()))
        let scenes = await broker.prompts
        XCTAssertEqual(scenes, [router.identityDecisionScene, router.identityDecisionScene].compactMap { $0 })
        XCTAssertEqual(router.screen, .empty)
        await router.stop()
        XCTAssertNil(router.activeRoute)
    }

    func testColdAndAlreadyActiveSceneIngressDrainOneAuthorizedInstall() async throws {
        for cold in [true, false] {
            let gate = DeepLinkSubmitGate()
            let owner = try DeepLinkOwnerFixture(submitGate: gate)
            let router = SceneRouter(sceneID: ScenePresentationID(), appShell: DeepLinkRouterShell(),
                                     broker: DeepLinkRouterBroker(), installation: makeFlow(owner))
            if cold {
                router.receiveInstallLink(link)
                await router.start(phase: .background)
                let beforeActivation = await owner.events
                XCTAssertTrue(beforeActivation.isEmpty)
                await router.transitionScene(to: .active)
            } else {
                await router.start(phase: .active)
                router.receiveInstallLink(link)
            }
            await gate.waitForSubmission()
            let admitted = await owner.events
            XCTAssertEqual(admitted, ["acquire", "inspect", "prepare", "submit"])
            router.receiveInstallLink(link)
            let duplicate = await owner.events
            XCTAssertEqual(duplicate, admitted)
            await gate.finish()
            await router.stop()
        }
    }

    func testSceneRetirementAfterSubmissionDetachesWithoutCancellingOwner() async throws {
        let gate = DeepLinkSubmitGate()
        let owner = try DeepLinkOwnerFixture(submitGate: gate)
        let flow = makeFlow(owner)
        let router = SceneRouter(sceneID: ScenePresentationID(), appShell: DeepLinkRouterShell(), broker: DeepLinkRouterBroker(),
                                 installation: flow)
        await router.start(phase: .active)
        let input = try flow.stage(link, in: router.sceneID)
        let routing = Task { await router.route(input) }
        await gate.waitForSubmission()
        await router.transitionScene(to: .background)
        await gate.finish()
        let staleResult = await routing.value
        XCTAssertNil(staleResult)
        XCTAssertNil(router.activeRoute)
        XCTAssertEqual(flow.progress(owner.ids.operation()), .submitted)
        await router.transitionScene(to: .active)
        let repeated = try flow.stage(link, in: router.sceneID)
        let reattached = await router.route(repeated)
        XCTAssertEqual(reattached, .operationNavigation(owner.ids.operation()))
        let effects = await owner.events
        XCTAssertEqual(effects, ["acquire", "inspect", "prepare", "submit", "release"])
        await router.stop()
    }

    private func makeFlow(_ owner: DeepLinkOwnerFixture) -> DeepLinkInstallation {
        DeepLinkInstallation(owners: owner.ports, clock: owner.clock, date: { owner.wallNow })
    }

    private func run(_ flow: DeepLinkInstallation, raw: String? = nil, decide: DeepLinkInstallDecision) async throws -> RouteDecision {
        let scene = origin()
        let route = try flow.stage(raw ?? link, in: scene.sceneID)
        return try await flow.route(route, interaction: .foreground, presentation: .init(scene: scene), decide: decide)
    }

    private func origin() -> IdentityDecisionScene {
        IdentityDecisionScene(sceneID: ScenePresentationID(), registration: SceneRegistrationIdentity(generation: 1), activitySequence: 1)
    }

    private func choices(_ owner: DeepLinkOwnerFixture, download: DecisionChoice = .approve,
                         install: DecisionChoice = .approve) -> DeepLinkInstallDecision {
        { request, disclosure, _, _ in
            switch disclosure {
            case .download:
                await owner.record("downloadPrompt")
                return Self.answer(request, choice: download)
            case .install:
                await owner.record("installPrompt")
                return Self.answer(request, choice: install)
            }
        }
    }

    nonisolated static func answer(_ request: DecisionRequest, choice: DecisionChoice) -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                       generations: request.generations, choice: choice)
    }

    @discardableResult
    private func expectFailure(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               operation: () async throws -> RouteDecision) async -> Failure? {
        do {
            _ = try await operation()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            return failure
        } catch {
            XCTFail("Expected typed Failure, received \(error)", file: file, line: line)
        }
        return nil
    }
}

private final class DeepLinkTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64
    init(_ initial: MonotonicInstant) { time = initial.uptimeNanoseconds }
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: time) } }
    func advance(_ amount: UInt64) { lock.withLock { time += amount } }
}

private actor DeepLinkChoiceGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var decision: (DecisionRequest, CheckedContinuation<DecisionAnswer, Never>)?
    func answer(_ request: DecisionRequest) async -> DecisionAnswer {
        await withCheckedContinuation { continuation in
            decision = (request, continuation)
            waiter?.resume()
            waiter = nil
        }
    }
    func waitForPrompt() async {
        guard decision == nil else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func approve() {
        guard let (request, continuation) = decision else { return }
        decision = nil
        continuation.resume(returning: BSTAPP0010Tests.answer(request, choice: .approve))
    }
}

private actor DeepLinkSubmitGate {
    private var start: CheckedContinuation<Void, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            completion = continuation
            start?.resume()
            start = nil
        }
    }

    func waitForSubmission() async {
        guard completion == nil else { return }
        await withCheckedContinuation { start = $0 }
    }

    func finish() {
        completion?.resume()
        completion = nil
    }
}

private struct DeepLinkRouterShell: AppShellPort {
    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: .ready, interruptedOperationIDs: [], onboardingSteps: [])
    }
    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        throw DeepLinkOwnerFixture.failure(.unavailable)
    }
    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        throw DeepLinkOwnerFixture.failure(.unavailable)
    }
    func transition(_ phase: AppScenePhase) async {}
}

private actor DeepLinkRouterBroker: SceneDecisionBrokerPort {
    private(set) var prompts: [IdentityDecisionScene] = []
    private var stream: AsyncStream<SceneDecisionEvent>.Continuation?
    func registerScene(_ sceneID: ScenePresentationID, identity: SceneRegistrationIdentity) async -> AsyncStream<SceneDecisionEvent>? {
        let pair = AsyncStream<SceneDecisionEvent>.makeStream()
        stream = pair.continuation
        return pair.stream
    }
    func setScene(_ sceneID: ScenePresentationID, identity: SceneRegistrationIdentity,
                  transitionSequence: UInt64, active: Bool) async {}
    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async { stream?.finish() }
    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws {}
    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool { false }
    func requestDeepLinkInstall(_ request: DecisionRequest, disclosure: DeepLinkInstallDisclosure, scene: IdentityDecisionScene,
                                validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        guard validity.isCurrent else { throw DeepLinkOwnerFixture.failure(.cancelled) }
        prompts.append(scene)
        return BSTAPP0010Tests.answer(request, choice: .approve)
    }
}

private actor DeepLinkOwnerFixture: ArtifactsPort, AppManagementPort {
    enum Fault {
        case none, foreignLease, foreignManifest, foreignProvisioningTarget, inspectionStorageFailure
        case unclassifiedInspectionFailure, unknownSubmit, foreignHandle
    }

    nonisolated let ids = DeterministicTestIdentifiers(namespace: 10)
    nonisolated let clock = DeterministicTestClock(instant: MonotonicInstant(uptimeNanoseconds: 100))
    nonisolated let wallNow = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated let context: InstalledAppsContext
    nonisolated let artifact: ArtifactRef
    nonisolated let manifest: BundleManifest
    private let fault: Fault
    private let allowsHTTP: Bool
    private let submitGate: DeepLinkSubmitGate?
    private var revision: UInt64 = 7
    private var durable: OperationSnapshot?
    private var requestedOperation: UInt32 = 1
    private(set) var events: [String] = []
    private(set) var submitted: AppPlan?
    private(set) var lastAcquisition: AcquisitionSpec?
    private(set) var httpConsent: HTTPOriginConsent?

    nonisolated var ports: DeepLinkInstallOwners {
        DeepLinkInstallOwners(artifacts: self, applications: self) { fingerprint, _ in try await self.admission(fingerprint) }
    }

    init(fault: Fault = .none, allowsHTTP: Bool = false, submitGate: DeepLinkSubmitGate? = nil) throws {
        self.fault = fault
        self.allowsHTTP = allowsHTTP
        self.submitGate = submitGate
        let scope = try Scope(installationID: ids.installation(), accountID: ids.account(),
                              teamID: AppleTeamID(rawValue: "TEAM123456"), deviceID: ids.device())
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), session: SessionGeneration(rawValue: 2),
                                             team: TeamGeneration(rawValue: 3), device: DeviceGeneration(rawValue: 4))
        context = try InstalledAppsContext(scope: scope, configurationRevision: ConfigurationRevision(rawValue: 7), generations: generations)
        let bytes = try DeterministicOperationFixture.digest(10)
        let id = ArtifactID(digest: ArtifactContentDigest(digest: bytes), kind: ArtifactKindID(rawValue: "ipa"))
        let manifestID = ManifestID(digest: try DeterministicOperationFixture.digest(11))
        artifact = try ArtifactRef(id: id, byteCount: 4096, manifestID: manifestID, storageReferenceID: ids.observation().rawValue)
        manifest = try Self.manifest(id: id, manifestID: manifestID, digest: bytes)
    }

    func record(_ item: String) { events.append(item) }
    func advanceRevision() { revision += 1 }

    func settleCancellation() throws {
        let original = try XCTUnwrap(durable)
        durable = try OperationSnapshot(restoring: original.plan, attemptID: original.attemptID,
            revision: EventSequence(rawValue: original.revision.rawValue + 1), state: .cancelled, phase: nil,
            progress: original.progress, effects: [], cancellationRequested: true, failure: nil, completion: nil,
            waitingPrerequisite: nil, recoveryReason: nil, executionMode: .normal, retryOf: nil)
        requestedOperation += 1
    }

    private func admission(_ fingerprint: DownloadRequestFingerprint) throws -> DeepLinkInstallAdmission {
        let current = try InstalledAppsContext(scope: context.scope, configurationRevision: ConfigurationRevision(rawValue: revision),
                                               generations: context.generations)
        let existing = durable.flatMap { snapshot in
            lastAcquisition?.download.requestFingerprint == fingerprint
                ? DeepLinkInstallAdmission.Existing(fingerprint: fingerprint, snapshot: snapshot) : nil
        }
        return DeepLinkInstallAdmission(context: current, platform: manifest.platform, allowsHTTP: allowsHTTP, existing: existing)
    }

    func acquire(_ input: AcquisitionSpec, policy: AcquisitionPolicy) async throws -> ArtifactLease {
        events.append("acquire")
        lastAcquisition = input
        httpConsent = policy.httpOriginConsent
        try input.validate(policy: policy, operation: input.operation, scope: context.scope, generations: context.generations, at: clock.now())
        let operation = fault == .foreignLease ? OperationIdentity(operationID: ids.operation(999), attemptID: ids.attempt()) : input.operation
        return try ArtifactLease(id: ids.observation(2).rawValue, artifact: artifact, operation: operation, scope: input.scope,
                                 generations: input.generations, deadline: input.deadline, issuedAt: clock.now())
    }

    func inspect(_ artifact: ArtifactRef, policy: ArchivePolicy) async throws -> BundleManifest {
        events.append("inspect")
        if fault == .inspectionStorageFailure { throw Self.failure(.persistenceFailure) }
        if fault == .unclassifiedInspectionFailure {
            throw NSError(domain: "private-archive-query-sentinel", code: 9)
        }
        if fault == .foreignManifest {
            let foreign = try DeterministicOperationFixture.digest(99)
            return try Self.manifest(id: ArtifactID(digest: ArtifactContentDigest(digest: foreign), kind: artifact.id.kind),
                                     manifestID: manifest.id, digest: foreign)
        }
        return manifest
    }

    func release(_ lease: ArtifactLease) async { events.append("release") }

    func prepare(_ command: AppCommand, context selection: SelectionContext) async throws -> AppPlan {
        events.append("prepare")
        let operation = OperationIdentity(operationID: ids.operation(requestedOperation),
                                          attemptID: ids.attempt(requestedOperation), requestID: ids.request(requestedOperation))
        let digest = try DeterministicOperationFixture.digest(12)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: selection.scope,
            configurationRevision: selection.configurationRevision, generations: selection.generations,
            deadline: OperationDeadline(instant: wallNow.addingTimeInterval(120)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: frozen, requestID: ids.request(requestedOperation),
            version: OperationPlanVersion(revision: 1, digest: digest), deadline: selection.deadline)
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "synthetic", revision: "1"),
            artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone", protocolKind: .lockdown,
            route: .usb, service: DeviceServiceID(rawValue: "fixture"), featureVariant: "host")
        let required: [DeviceCapability] = [.artifactTransfer, .installedAppQuery, .ipaInstall]
        let snapshots = try required.map { capability in
            try CapabilitySnapshot(target: ids.device(), capability: capability, key: key,
                status: .qualified(ids.observation(3)), generations: selection.generations, observedAt: clock.now(),
                expiresAt: selection.deadline.instant)
        }
        return try AppPlan(command: command, selection: selection, operationPlan: plan, attemptID: operation.attemptID,
            expectedInstalledApplications: [], capabilitySnapshots: snapshots, inputArtifact: artifact, manifest: manifest,
            provisionPlan: provision(operation, plan: plan), issuedAt: clock.now())
    }

    private func provision(_ operation: OperationIdentity, plan: OperationPlan) throws -> ProvisionPlan {
        let scope = try AccountTeamScope(scope: context.scope, generations: context.generations)
        let team = AccountTeamKey(accountID: ids.account(), appleTeamID: AppleTeamID(rawValue: "TEAM123456"))
        let digest = try DeterministicOperationFixture.digest(12)
        let key = SigningIdentityKey(certificateID: CertificateID(digest: digest), keyID: KeyID(rawValue: ids.observation(4).rawValue),
                                    publicKeyFingerprint: PublicKeyFingerprint(digest: digest), accountTeam: team)
        let keyGenerations = ContextGenerations(account: context.generations.account, team: context.generations.team)
        let policy = try IdentityPolicy(use: .appleService, requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil)
        let identity = try IdentitySelection(identityID: IdentityID(rawValue: ids.observation(5).rawValue), signingKey: key,
            keyOwner: .team(team), keyGenerations: keyGenerations, policy: policy)
        let certificate = try CertificateMetadata(certificateID: key.certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: CertificateDistinguishedName(rawValue: "CN=Synthetic"), issuer: CertificateDistinguishedName(rawValue: "CN=Fixture"),
            teamClaim: team, remoteCertificateID: nil,
            validity: CertificateValidity(notBefore: wallNow.addingTimeInterval(-100), notAfter: wallNow.addingTimeInterval(120)),
            issuerTrust: .trusted, revocation: CertificateRevocationEvidence(status: .good, evidenceLevel: .serviceAcknowledged, observedAt: wallNow))
        let identityReport = try IdentityReport(identityID: identity.identityID, signingKey: key, keyOwner: .team(team),
            scope: scope.scope, generations: keyGenerations, revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .active, keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []), observedAt: wallNow)
        let path = try BundleRelativePath(rawValue: "Payload/Sample.app")
        let bundle = fault == .foreignProvisioningTarget ? OriginalBundleID(rawValue: "org.example.other") : manifest.originalMainBundleID
        let target = try BundleTarget(path: path, kind: .application, originalBundleID: bundle,
            effectiveBundleID: EffectiveBundleID(rawValue: bundle.rawValue), entitlements: ProvisioningEntitlements(entries: []))
        let device = try PortalDeviceIdentifier(rawValue: "synthetic-device")
        let resource = try PortalResourceKey(accountTeam: team, kind: .device, resourceID: "device-fixture")
        let descriptor = try PortalDeviceDescriptor(key: resource, identifier: device,
            displayName: PortalDisplayName(rawValue: "Synthetic"), status: .enabled,
            version: .server(PortalResourceRevision(rawValue: "fixture-1")))
        let observed = try PortalSnapshot(scope: scope, kind: .device, revision: PortalSnapshotRevision(rawValue: 1),
            page: PortalPageRequest(limit: 4), resources: [.device(descriptor)], fetchedAt: wallNow)
        let request = try ProvisionRequest(scope: scope, expectedDevice: device, identity: identity, identityReport: identityReport,
            targetGraph: [target], portalSnapshots: [observed], operation: operation, context: plan.context, deadline: plan.deadline)
        return try ProvisionPlan(authorization: BundleAuthorizationPlan(request: request, planRevision: ProfilePlanDigest(digest: digest)),
            profileSources: [ProfilePlanEntry(targetPath: path, source: .acquireNew)])
    }

    func submit(_ plan: AppPlan, idempotencyKey: RequestID) async throws -> OperationHandle {
        guard plan.approvals.last?.answer.choice == .approve, plan.operationPlan.requestID == idempotencyKey else {
            throw Self.failure(.userRejected)
        }
        events.append("submit")
        if let submitGate { await submitGate.pause() }
        try Task.checkCancellation()
        submitted = plan
        let cursor = EventSequence(rawValue: 3)
        let ambiguous = fault == .unknownSubmit || fault == .foreignHandle
        durable = try OperationSnapshot(restoring: plan.operationPlan, attemptID: plan.attemptID, revision: cursor,
            state: ambiguous ? .interrupted : .queued, phase: nil,
            progress: OperationProgress(completedUnits: 0, totalUnits: nil, sequence: EventSequence(rawValue: 0)),
            effects: [], cancellationRequested: false, failure: nil, completion: nil, waitingPrerequisite: nil,
            recoveryReason: nil, executionMode: .normal, retryOf: nil)
        if fault == .unknownSubmit { throw Self.failure(.persistenceFailure) }
        return OperationHandle(operationID: fault == .foreignHandle ? ids.operation(99) : plan.operationID, cursor: cursor)
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        events.append("snapshot")
        guard let durable, durable.operationID == id else { throw Self.failure(.unavailable) }
        return durable
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        events.append("reconcile")
        guard let durable, durable.operationID == id else { throw Self.failure(.unavailable) }
        return try RecoveryPlan(id: ids.observation(6).rawValue, snapshot: durable, currentScope: durable.scope,
            currentGenerations: durable.generations, action: .requireUserAction, expiresAt: durable.plan.deadline, issuedAt: clock.now())
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        throw Self.failure(.unavailable)
    }
    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        events.append("unexpectedCancel")
        throw Self.failure(.unavailable)
    }
    func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle {
        events.append("unexpectedRecover")
        throw Self.failure(.unavailable)
    }
    func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        throw Self.failure(.unavailable)
    }
    func stage(_ artifact: ArtifactRef, operation: OperationID) async throws -> StageLease { throw Self.failure(.unavailable) }
    func customize(_ plan: CustomizationPlan, stage: StageLease) async throws -> PreparedBundle { throw Self.failure(.unavailable) }
    func sign(_ plan: SigningPlan, stage: StageLease, identity: SigningLease) async throws -> SigningArtifact { throw Self.failure(.unavailable) }
    func verify(_ artifact: ArtifactRef, policy: VerificationPolicy) async throws -> VerificationReport { throw Self.failure(.unavailable) }
    func package(_ signed: SigningArtifact, format: PackageFormat) async throws -> ArtifactLease { throw Self.failure(.unavailable) }
    func collect(_ request: CollectionRequest) async throws -> CollectionReport { throw Self.failure(.unavailable) }

    private static func manifest(id: ArtifactID, manifestID: ManifestID, digest: SHA256Digest) throws -> BundleManifest {
        let bundle = OriginalBundleID(rawValue: "com.example.fixture.sample")
        let target = try ManifestTarget(path: BundleRelativePath(rawValue: "Payload/Sample.app"), kind: .mainApplication,
            originalBundleID: bundle, executablePath: BundleRelativePath(rawValue: "Payload/Sample.app/Sample"),
            executableDigest: digest, infoPlistDigest: digest, byteCount: 1024)
        return try BundleManifest(id: manifestID, artifactID: id, revision: 1, originalMainBundleID: bundle, targets: [target],
                                  platform: ReleasePlatformID(rawValue: "ios"), expandedByteCount: 1024)
    }

    static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence, code: code, phase: .acquiring,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
    }
}
