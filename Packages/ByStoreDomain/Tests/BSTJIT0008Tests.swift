import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTJIT0008Tests: XCTestCase {
    func testPortAndPublicValuesAreSendableAndDoNotExposeTransientPayloads() throws {
        requireSendable((any DeveloperToolsPort).self)
        requireSendable(JITRequest.self)
        requireSendable(JITProcessIdentity.self)
        requireSendable(DeveloperTarget.self)
        requireSendable(DeveloperImagePlan.self)
        requireSendable(DeveloperPrerequisites.self)
        requireSendable(JITObservation.self)

        let fixture = try Fixture()
        XCTAssertFalse(isCodable(JITRequest.self))
        XCTAssertFalse(isCodable(JITObservation.self))
        XCTAssertFalse(isCodable(JITServerConsent.self))
        XCTAssertFalse(fixture.request.description.contains("jit.example.test"))
        XCTAssertFalse(fixture.request.debugDescription.contains("jit.example.test"))
        XCTAssertFalse(fixture.serverOrigin.description.contains("jit.example.test"))
        XCTAssertFalse(fixture.process.description.contains(String(fixture.process.processID)))
    }

    func testRequestFreezesApplicationProcessProtocolPathAndCapabilities() throws {
        let fixture = try Fixture()
        XCTAssertEqual(fixture.request.deviceID, fixture.deviceID)
        XCTAssertEqual(fixture.request.application, fixture.application)
        XCTAssertEqual(fixture.request.process, fixture.process)
        XCTAssertEqual(fixture.request.protocolKind, .remotePairing)
        XCTAssertEqual(fixture.request.capabilityRequest.capability, .debugAttach)
        XCTAssertEqual(fixture.request.requestID, fixture.requestID)

        let lockdown = try fixture.request(protocolKind: .lockdown, capability: .debugLaunch)
        XCTAssertEqual(lockdown.protocolKind, .lockdown)

        XCTAssertThrowsError(try fixture.request(capability: .debugLaunch)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.request(
            executionPath: .server(fixture.serverOrigin), capability: .debugAttach
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testPlaintextServerRequiresExplicitScopedForegroundConsent() throws {
        let fixture = try Fixture()
        let request = try fixture.plaintextServerRequest()
        let decisionContext = DecisionValidationContext(
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            generations: fixture.generations
        )
        XCTAssertNoThrow(try request.validateForSubmission(
            idempotencyKey: fixture.requestID,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            decisionContext: decisionContext,
            at: fixture.now
        ))

        XCTAssertThrowsError(try fixture.request(
            executionPath: .server(fixture.httpOrigin), capability: .processQuery,
            interactionPolicy: .foreground, consent: nil
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.plaintextServerRequest(interactionPolicy: .backgroundReadOnly)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try JITServerOrigin(URL(string: "http://user:password@jit.example.test/path")!))
        XCTAssertThrowsError(try JITServerOrigin(URL(string: "http://jit.example.test/?token=secret")!))
    }

    func testConsentRejectsWrongAttemptConsumedAnswerAndExpiry() throws {
        let fixture = try Fixture()
        let request = try fixture.plaintextServerRequest()
        let consent = try XCTUnwrap(request.consent)
        let wrongAttempt = DecisionValidationContext(
            operationID: fixture.operation.operationID,
            attemptID: Fixture.attemptID(88),
            generations: fixture.generations
        )
        XCTAssertThrowsError(try consent.validate(
            for: fixture.context,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            decisionContext: wrongAttempt,
            at: fixture.now
        ))

        let consumed = DecisionValidationContext(
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            generations: fixture.generations,
            consumedRequestIDs: [consent.request.id]
        )
        XCTAssertThrowsError(try consent.validate(
            for: fixture.context,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            decisionContext: consumed,
            at: fixture.now
        ))
        XCTAssertThrowsError(try consent.validate(
            for: fixture.context,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            decisionContext: fixture.decisionContext,
            at: consent.request.deadline.instant
        ))
    }

    func testRequestRejectsWrongDeviceApplicationProcessScopeGenerationAndService() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process(processID: 999),
            currentServices: fixture.services,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let changedApplication = InstalledApplicationRevisionBinding(
            installedApplicationID: InstalledAppID(Fixture.uuid(79)),
            key: fixture.application.key,
            revision: try InstalledApplicationRevision(rawValue: 80)
        )
        let changedApplicationProcess = try JITProcessIdentity(
            deviceID: fixture.deviceID,
            application: changedApplication,
            snapshot: ProcessSnapshot(
                bundleID: changedApplication.key.effectiveBundleID,
                processID: fixture.process.processID,
                generation: fixture.generations.device!,
                evidence: RedactedEvidence(level: .independentlyObserved)
            ),
            processStartObservationID: Fixture.observationID(81),
            processGeneration: fixture.process.processGeneration
        )
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: changedApplicationProcess,
            currentServices: fixture.services,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let otherDeviceScope = try Scope(
            installationID: fixture.scope.installationID,
            deviceID: Fixture.deviceID(77),
            appID: .installed(InstalledApplicationKey(
                deviceID: Fixture.deviceID(77),
                effectiveBundleID: fixture.application.key.effectiveBundleID
            ))
        )
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: otherDeviceScope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let changedScope = try Scope(
            installationID: Fixture.installationID(78),
            deviceID: fixture.deviceID,
            appID: .installed(fixture.application.key)
        )
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: changedScope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        ))

        let changedGenerations = ContextGenerations(
            device: DeviceGeneration(rawValue: 99), pairing: fixture.generations.pairing
        )
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: fixture.scope,
            currentGenerations: changedGenerations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let changedService = [ServiceGenerationReference(
            serviceID: fixture.services[0].serviceID,
            generation: ServiceGeneration(rawValue: 90)
        )]
        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: changedService,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testRequestEnforcesIdempotencyCancellationAndMonotonicDeadline() async throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.request.validateForSubmission(
            idempotencyKey: Fixture.requestID(80),
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        XCTAssertThrowsError(try fixture.request.validateFrozenContext(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.context.deadline.instant
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }

        let cancelled = Task { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            try fixture.request.validateFrozenContext(
                currentScope: fixture.scope,
                currentGenerations: fixture.generations,
                currentProcess: fixture.process,
                currentServices: fixture.services,
                at: fixture.now
            )
        }
        do {
            try await cancelled.value
            XCTFail("A cancelled operation must not pass request validation.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    func testPrerequisitesKeepChecksIndependentAndUnsupportedCapabilityIsNotReady() throws {
        let fixture = try Fixture()
        let prerequisites = try fixture.prerequisites()
        XCTAssertEqual(prerequisites.facts.count, 7)
        XCTAssertTrue(prerequisites.isReadyForSubmission(at: fixture.now))
        XCTAssertNoThrow(try prerequisites.requireReadyForSubmission(at: fixture.now))
        XCTAssertNoThrow(try prerequisites.validate(
            for: fixture.request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        ))

        let missingImage = try fixture.prerequisites(stateForImage: .notSatisfied)
        XCTAssertFalse(missingImage.isReadyForSubmission(at: fixture.now))
        XCTAssertThrowsError(try missingImage.requireReadyForSubmission(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }

        let unsupported = try fixture.prerequisites(capabilityStatus: .unsupported(.unsupportedProtocol))
        XCTAssertFalse(unsupported.isReadyForSubmission(at: fixture.now))
        XCTAssertThrowsError(try unsupported.requireReadyForSubmission(at: fixture.now))

        XCTAssertThrowsError(try fixture.prerequisites(omittingManifest: true)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let factBoundary = MonotonicInstant(uptimeNanoseconds: fixture.now.uptimeNanoseconds + 1)
        let expiredFactSet = try fixture.prerequisites(factExpiry: factBoundary)
        XCTAssertFalse(expiredFactSet.isReadyForSubmission(at: factBoundary))
        XCTAssertThrowsError(try expiredFactSet.validate(
            for: fixture.request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: factBoundary
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
    }

    func testImagePlanBindsTrustedOriginHashesBuildArchitectureAndPersonalization() throws {
        let fixture = try Fixture()
        let plan = try fixture.imagePlan()
        XCTAssertEqual(plan.operatingSystemBuild, fixture.identity.operatingSystemBuild)
        XCTAssertEqual(plan.architecture, fixture.architecture)
        XCTAssertEqual(plan.imageDigest, plan.image.reference.id.digest)
        XCTAssertNotNil(plan.trustcacheDigest)
        XCTAssertNotNil(plan.manifestDigest)
        XCTAssertNoThrow(try plan.validate(
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        ))
        XCTAssertFalse(plan.debugDescription.contains("developer.example.test"))

        XCTAssertThrowsError(try fixture.imagePlan(personalization: .required, omitManifest: true)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.imagePlan(originURL: URL(string: "http://developer.example.test/image.dmg")!)) {
            XCTAssertEqual(($0 as? Failure)?.domain, .security)
        }
        XCTAssertThrowsError(try DeveloperArchitecture("arm64\nsecret"))
    }

    func testAcknowledgementIsNotIndependentActivationAndStaleSessionCannotRemainValid() throws {
        let fixture = try Fixture()
        let serverRequest = try fixture.request(
            executionPath: .server(fixture.serverOrigin), capability: .processQuery
        )
        let acknowledged = try JITObservation(
            sessionID: Fixture.sessionID(1), sessionGeneration: JITSessionGeneration(rawValue: 1),
            request: serverRequest, serviceGenerations: fixture.services,
            state: .serverAcknowledged(RedactedEvidence(level: .serviceAcknowledged)),
            observedAt: fixture.now, expiresAt: fixture.factExpiry
        )
        XCTAssertEqual(acknowledged.effectCertainty, .partial)
        XCTAssertThrowsError(try JITObservation(
            sessionID: Fixture.sessionID(2), sessionGeneration: JITSessionGeneration(rawValue: 1),
            request: serverRequest, serviceGenerations: fixture.services,
            state: .serverAcknowledged(RedactedEvidence(level: .independentlyObserved)),
            observedAt: fixture.now, expiresAt: fixture.factExpiry
        ))

        let verified = try JITObservation(
            sessionID: Fixture.sessionID(3), sessionGeneration: JITSessionGeneration(rawValue: 1),
            request: serverRequest, serviceGenerations: fixture.services,
            state: .independentlyVerified(RedactedEvidence(level: .independentlyObserved)),
            observedAt: fixture.now, expiresAt: fixture.factExpiry
        )
        XCTAssertEqual(verified.effectCertainty, .confirmed)
        XCTAssertNoThrow(try verified.validate(
            for: serverRequest,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            currentSessionGeneration: JITSessionGeneration(rawValue: 1),
            at: fixture.now
        ))

        XCTAssertThrowsError(try verified.validate(
            for: serverRequest,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process(processID: 900),
            currentServices: fixture.services,
            currentSessionGeneration: JITSessionGeneration(rawValue: 1),
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try verified.validate(
            for: serverRequest,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            currentSessionGeneration: JITSessionGeneration(rawValue: 2),
            at: fixture.now
        ))
        XCTAssertThrowsError(try verified.validate(
            for: serverRequest,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: [ServiceGenerationReference(
                serviceID: fixture.services[0].serviceID, generation: ServiceGeneration(rawValue: 99)
            )],
            currentSessionGeneration: JITSessionGeneration(rawValue: 1),
            at: fixture.now
        ))
    }

    func testUnknownOutcomeUsesSharedRecoveryPlanAndWrongOwnerIsRejected() throws {
        let fixture = try Fixture()
        let request = try fixture.request()
        let recovery = try fixture.recoveryPlan()
        XCTAssertEqual(recovery.owner, .developerTools)
        XCTAssertEqual(recovery.action, .reconcileEffects)
        XCTAssertEqual(recovery.effectCertainty, .unknown)

        let observation = try JITObservation(
            sessionID: Fixture.sessionID(22), sessionGeneration: JITSessionGeneration(rawValue: 2),
            request: request, serviceGenerations: fixture.services,
            state: .unknown(recovery), observedAt: fixture.now, expiresAt: fixture.factExpiry
        )
        XCTAssertEqual(observation.effectCertainty, .unknown)

        let baseBackupSnapshot = try fixture.snapshot(kind: .backup)
        let wrongOwnerSnapshot = OperationSnapshot(
            plan: baseBackupSnapshot.plan,
            attemptID: baseBackupSnapshot.attemptID,
            revision: EventSequence(rawValue: 1),
            state: .waitingPrerequisites,
            phase: nil,
            progress: try OperationProgress(completedUnits: 0, totalUnits: nil, sequence: EventSequence(rawValue: 1)),
            effects: [],
            cancellationRequested: false,
            failure: nil,
            completion: nil,
            waitingPrerequisite: .capability,
            recoveryReason: nil,
            executionMode: .normal,
            retryOf: nil
        )
        let wrongOwnerPlan = try RecoveryPlan(
            id: UUID(), snapshot: wrongOwnerSnapshot, currentScope: fixture.scope,
            currentGenerations: fixture.generations, action: .requireUserAction,
            expiresAt: MonotonicDeadline(instant: fixture.context.deadline.instant), issuedAt: fixture.now
        )
        XCTAssertThrowsError(try JITObservation(
            sessionID: Fixture.sessionID(23), sessionGeneration: JITSessionGeneration(rawValue: 2),
            request: request, serviceGenerations: fixture.services,
            state: .unknown(wrongOwnerPlan), observedAt: fixture.now, expiresAt: fixture.factExpiry
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testExternalPortConformerUsesSharedOperationObservationContracts() async throws {
        let fixture = try Fixture()
        let port = DeveloperToolsPortFake(fixture: fixture)
        let expectedPrerequisites = try fixture.prerequisites()
        let returnedPrerequisites = try await port.prerequisites(fixture.request)
        XCTAssertEqual(returnedPrerequisites, expectedPrerequisites)
        let expectedImagePlan = try fixture.imagePlan()
        let returnedImagePlan = try await port.prepareImage(fixture.target())
        XCTAssertEqual(returnedImagePlan, expectedImagePlan)
        let handle = try await port.submit(fixture.request, idempotencyKey: fixture.requestID)
        XCTAssertEqual(handle.operationID, fixture.operation.operationID)
        let returnedSession = try await port.session(Fixture.sessionID(1))
        XCTAssertEqual(returnedSession.effectCertainty, .partial)
        let snapshot = try await port.snapshot(fixture.operation.operationID)
        XCTAssertEqual(snapshot.operationID, fixture.operation.operationID)
        let cancellation = try await port.cancel(fixture.operation.operationID)
        XCTAssertEqual(cancellation, .accepted)
        let recovery = try await port.reconcile(fixture.operation.operationID)
        XCTAssertEqual(recovery, try fixture.recoveryPlan())
        let stream = try await port.events(fixture.operation.operationID, after: EventSequence(rawValue: 0))
        for try await _ in stream { XCTFail("Synthetic stream should be empty.") }
    }
}

private struct Fixture {
    let deviceID: DeviceID
    let requestID: RequestID
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let context: DeviceRequestContext
    let application: InstalledApplicationRevisionBinding
    let process: JITProcessIdentity
    let services: [ServiceGenerationReference]
    let now: MonotonicInstant
    let factExpiry: MonotonicInstant
    let identity: DeviceIdentitySnapshot
    let architecture: DeveloperArchitecture
    let serverOrigin: JITServerOrigin
    let httpOrigin: JITServerOrigin
    let decisionContext: DecisionValidationContext
    let request: JITRequest

    init() throws {
        deviceID = Self.deviceID(1)
        requestID = Self.requestID(2)
        operation = OperationIdentity(
            operationID: Self.operationID(3), attemptID: Self.attemptID(4), requestID: requestID
        )
        let appKey = InstalledApplicationKey(
            deviceID: deviceID, effectiveBundleID: EffectiveBundleID("org.example.runner")
        )
        application = InstalledApplicationRevisionBinding(
            installedApplicationID: InstalledAppID(Self.uuid(5)),
            key: appKey,
            revision: try InstalledApplicationRevision(rawValue: 6)
        )
        scope = try Scope(
            installationID: Self.installationID(7), deviceID: deviceID, appID: .installed(appKey)
        )
        generations = ContextGenerations(device: DeviceGeneration(rawValue: 8), pairing: PairingGeneration(rawValue: 9))
        now = MonotonicInstant(uptimeNanoseconds: 100)
        factExpiry = MonotonicInstant(uptimeNanoseconds: 2_000)
        context = DeviceRequestContext(
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        )
        process = try JITProcessIdentity(
            deviceID: deviceID,
            application: application,
            snapshot: try ProcessSnapshot(
                bundleID: appKey.effectiveBundleID,
                processID: 123,
                generation: generations.device!,
                evidence: RedactedEvidence(level: .independentlyObserved)
            ),
            processStartObservationID: Self.observationID(10),
            processGeneration: JITProcessGeneration(rawValue: 11)
        )
        services = [ServiceGenerationReference(
            serviceID: DeviceServiceID("debugserver"), generation: ServiceGeneration(rawValue: 12)
        )]
        let fingerprint = try Self.digest(13)
        let peer = PairingPeerBinding(
            deviceID: deviceID,
            protocolKind: .remotePairing,
            liveIdentifier: try DevicePeerIdentifier("SYNTHETIC-DEVICE-01"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: fingerprint)
        )
        identity = try DeviceIdentitySnapshot(
            peer: peer,
            model: "Synthetic Device",
            productType: "Synthetic1,1",
            operatingSystemBuild: "23A100",
            evidence: RedactedEvidence(level: .cryptographicallyVerified)
        )
        architecture = try DeveloperArchitecture("arm64e")
        serverOrigin = try JITServerOrigin(URL(string: "https://jit.example.test")!)
        httpOrigin = try JITServerOrigin(URL(string: "http://jit.example.test")!)
        decisionContext = DecisionValidationContext(
            operationID: operation.operationID, attemptID: operation.attemptID, generations: generations
        )
        request = try Self.makeRequest(
            context: context,
            application: application,
            process: process,
            protocolKind: .remotePairing,
            executionPath: .direct,
            capability: .debugAttach,
            interactionPolicy: .foreground,
            consent: nil,
            services: services
        )
    }

    func request(
        protocolKind: PairingProtocol = .remotePairing,
        executionPath: JITExecutionPath = .direct,
        capability: DeviceCapability = .debugAttach,
        interactionPolicy: InteractionPolicy = .foreground,
        consent: JITServerConsent? = nil
    ) throws -> JITRequest {
        try Self.makeRequest(
            context: context,
            application: application,
            process: process,
            protocolKind: protocolKind,
            executionPath: executionPath,
            capability: capability,
            interactionPolicy: interactionPolicy,
            consent: consent,
            services: services
        )
    }

    func request(
        executionPath: JITExecutionPath,
        capability: DeviceCapability,
        interactionPolicy: InteractionPolicy = .foreground,
        consent: JITServerConsent? = nil
    ) throws -> JITRequest {
        try request(
            protocolKind: .remotePairing,
            executionPath: executionPath,
            capability: capability,
            interactionPolicy: interactionPolicy,
            consent: consent
        )
    }

    func plaintextServerRequest(interactionPolicy: InteractionPolicy = .foreground) throws -> JITRequest {
        let decision = try DecisionRequest(
            id: Self.decisionID(14),
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            generations: generations,
            deadline: context.deadline,
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: decision.id,
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            generations: generations,
            choice: .approve
        )
        let consent = try JITServerConsent(origin: httpOrigin, request: decision, answer: answer)
        return try request(
            executionPath: .server(httpOrigin), capability: .processQuery,
            interactionPolicy: interactionPolicy, consent: consent
        )
    }

    func process(processID: UInt32 = 123) throws -> JITProcessIdentity {
        try JITProcessIdentity(
            deviceID: deviceID,
            application: application,
            snapshot: ProcessSnapshot(
                bundleID: application.key.effectiveBundleID,
                processID: processID,
                generation: generations.device!,
                evidence: RedactedEvidence(level: .independentlyObserved)
            ),
            processStartObservationID: Self.observationID(UInt8(truncatingIfNeeded: processID)),
            processGeneration: JITProcessGeneration(rawValue: UInt64(processID))
        )
    }

    func capabilityRequest(
        capability: DeviceCapability,
        protocolKind: PairingProtocol = .remotePairing,
        service: DeviceServiceID = DeviceServiceID("debugserver")
    ) throws -> CapabilityRequest {
        let key = try CapabilityKey(
            backend: DeviceBackendRevision(identifier: "synthetic-device", revision: "1"),
            artifactDigest: Self.digest(15),
            osBuild: identity.operatingSystemBuild,
            deviceFamily: "SyntheticPhone",
            protocolKind: protocolKind,
            route: .usb,
            service: service,
            featureVariant: capability.rawValue
        )
        return try CapabilityRequest(target: deviceID, capability: capability, key: key, context: context)
    }

    static func makeRequest(
        context: DeviceRequestContext,
        application: InstalledApplicationRevisionBinding,
        process: JITProcessIdentity,
        protocolKind: PairingProtocol,
        executionPath: JITExecutionPath,
        capability: DeviceCapability,
        interactionPolicy: InteractionPolicy,
        consent: JITServerConsent?,
        services: [ServiceGenerationReference]
    ) throws -> JITRequest {
        let serviceID = services.first?.serviceID ?? DeviceServiceID("debugserver")
        let key = try CapabilityKey(
            backend: DeviceBackendRevision(identifier: "synthetic-device", revision: "1"),
            artifactDigest: digest(15),
            osBuild: "23A100",
            deviceFamily: "SyntheticPhone",
            protocolKind: protocolKind,
            route: .usb,
            service: serviceID,
            featureVariant: capability.rawValue
        )
        let capabilityRequest = try CapabilityRequest(
            target: process.deviceID, capability: capability, key: key, context: context
        )
        return try JITRequest(
            context: context,
            application: application,
            process: process,
            protocolKind: protocolKind,
            executionPath: executionPath,
            consent: consent,
            interactionPolicy: interactionPolicy,
            capabilityRequest: capabilityRequest,
            requiredServices: services
        )
    }

    func prerequisites(
        stateForImage: DeveloperPrerequisiteState = .satisfied,
        capabilityStatus: CapabilityStatus = .qualified(Self.observationID(16)),
        omittingManifest: Bool = false,
        factExpiry: MonotonicInstant? = nil
    ) throws -> DeveloperPrerequisites {
        let capabilityRequest = request.capabilityRequest
        let capability = try CapabilitySnapshot(
            target: deviceID,
            capability: capabilityRequest.capability,
            key: capabilityRequest.key,
            status: capabilityStatus,
            generations: generations,
            observedAt: now,
            expiresAt: self.factExpiry
        )
        let expiry = factExpiry ?? self.factExpiry
        let evidence = RedactedEvidence(level: .independentlyObserved)
        var facts: [DeveloperPrerequisiteFact] = [
            try fact(.deviceUnlocked, evidence: evidence, expiry: expiry),
            try fact(.developerModeEnabled, evidence: evidence, expiry: expiry),
            try fact(.applicationRunning, evidence: evidence, process: process, expiry: expiry),
            try fact(.compatibleDeveloperImage, evidence: evidence, state: stateForImage, expiry: expiry),
            try fact(.trustcacheAvailable, evidence: evidence, expiry: expiry)
        ]
        if !omittingManifest { facts.append(try fact(.manifestAvailable, evidence: evidence, expiry: expiry)) }
        for service in services {
            facts.append(try fact(.requiredService(service.serviceID), evidence: evidence, service: service, expiry: expiry))
        }
        return try DeveloperPrerequisites(request: request, capability: capability, facts: facts)
    }

    func fact(
        _ kind: DeveloperPrerequisiteKind,
        evidence: RedactedEvidence,
        state: DeveloperPrerequisiteState = .satisfied,
        process: JITProcessIdentity? = nil,
        service: ServiceGenerationReference? = nil,
        expiry: MonotonicInstant
    ) throws -> DeveloperPrerequisiteFact {
        try DeveloperPrerequisiteFact(
            kind: kind,
            state: state,
            observationID: Self.observationID(UInt8(truncatingIfNeeded: expiry.uptimeNanoseconds)),
            evidence: evidence,
            generations: generations,
            process: process,
            service: service,
            observedAt: now,
            expiresAt: expiry
        )
    }

    func target() throws -> DeveloperTarget {
        try DeveloperTarget(
            identity: identity,
            architecture: architecture,
            personalization: .required,
            capabilityRequest: capabilityRequest(capability: .developerImageQuery, service: DeviceServiceID("image-query"))
        )
    }

    func imagePlan(
        personalization: DeveloperImagePersonalizationRequirement = .required,
        omitManifest: Bool = false,
        originURL: URL = URL(string: "https://developer.example.test/image.dmg")!
    ) throws -> DeveloperImagePlan {
        let target = try target()
        let source = AcquisitionSource.remote(originURL)
        let image = try developerImageArtifact(kind: "developer-image", value: 21)
        let trustcache = try developerImageArtifact(kind: "developer-trustcache", value: 22)
        let manifest = try developerImageArtifact(kind: "developer-manifest", value: 23)
        let typedDigest = image.digest
        let origin = try DeveloperImageOrigin(
            source: source,
            evidence: RedactedEvidence(
                level: .cryptographicallyVerified,
                expectedDigest: typedDigest.digest,
                actualDigest: typedDigest.digest
            ),
            expectedDigest: typedDigest
        )
        let acquisition = try AcquisitionSpec(
            download: DownloadIdentity(
                downloadID: DownloadID(Self.uuid(24)),
                requestFingerprint: DownloadRequestFingerprint(digest: Self.digest(25))
            ),
            operation: operation,
            scope: scope,
            generations: generations,
            source: source,
            expectedDigest: typedDigest,
            expectedByteCount: image.reference.byteCount,
            deadline: context.deadline
        )
        return try DeveloperImagePlan(
            target: target,
            acquisition: acquisition,
            origin: origin,
            image: image,
            trustcache: trustcache,
            manifest: omitManifest ? nil : manifest,
            operatingSystemBuild: identity.operatingSystemBuild,
            architecture: architecture,
            personalization: personalization
        )
    }

    func developerImageArtifact(kind: String, value: UInt8) throws -> DeveloperImageArtifact {
        let digest = ArtifactContentDigest(digest: try Self.digest(value))
        let reference = try ArtifactRef(
            id: ArtifactID(digest: digest, kind: ArtifactKindID(kind)),
            byteCount: 128,
            storageReferenceID: Self.uuid(value)
        )
        let dimensions = VerificationDimension.allCases
        let findings = try dimensions.map { dimension in
            try VerificationFinding(
                dimension: dimension,
                status: .passed,
                evidence: RedactedEvidence(level: .cryptographicallyVerified)
            )
        }
        let policy = try VerificationPolicy(revision: 1, requiredDimensions: Set(dimensions))
        let report = try VerificationReport(artifact: reference, policy: policy, findings: findings)
        return try DeveloperImageArtifact(reference: reference, verification: report)
    }

    func recoveryPlan() throws -> RecoveryPlan {
        try recoveryPlan(for: .jit)
    }

    func snapshot(kind: OperationKind = .jit) throws -> OperationSnapshot {
        let frozen = try FrozenContext(
            operationID: operation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_800_000_000)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: kind,
            context: frozen,
            requestID: requestID,
            version: OperationPlanVersion(revision: 1, digest: Self.digest(26)),
            deadline: context.deadline
        )
        return try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
    }

    func recoveryPlan(for kind: OperationKind) throws -> RecoveryPlan {
        var snapshot = try self.snapshot(kind: kind)
        let intent = OperationEffectIntent(
            operationID: snapshot.operationID,
            effectID: Self.effectID(27),
            attemptID: snapshot.attemptID,
            planVersion: snapshot.plan.version,
            kind: .jitMutation,
            scope: snapshot.scope,
            generations: snapshot.generations,
            subjectIDs: [.device(deviceID), .installedApplication(application.key)],
            deadline: context.deadline,
            requiresObservation: true
        )
        let effect = OperationEffect(
            intent: intent, status: .unknown, certainty: .unknown, receipt: nil, observation: nil
        )
        snapshot = OperationSnapshot(
            plan: snapshot.plan,
            attemptID: snapshot.attemptID,
            revision: EventSequence(rawValue: 1),
            state: .recoveryRequired,
            phase: .observing,
            progress: try OperationProgress(completedUnits: 0, totalUnits: nil, sequence: EventSequence(rawValue: 1)),
            effects: [effect],
            cancellationRequested: false,
            failure: nil,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: .effectOutcomeUnknown,
            executionMode: .normal,
            retryOf: nil
        )
        return try RecoveryPlan(
            id: Self.uuid(28), snapshot: snapshot, currentScope: scope,
            currentGenerations: generations, action: .reconcileEffects,
            effectIDs: [intent.effectID],
            expiresAt: MonotonicDeadline(instant: context.deadline.instant),
            issuedAt: now
        )
    }

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func installationID(_ value: UInt8) -> InstallationID { InstallationID(uuid(value)) }
    static func deviceID(_ value: UInt8) -> DeviceID { DeviceID(uuid(value)) }
    static func requestID(_ value: UInt8) -> RequestID { RequestID(uuid(value)) }
    static func operationID(_ value: UInt8) -> OperationID { OperationID(uuid(value)) }
    static func attemptID(_ value: UInt8) -> AttemptID { AttemptID(uuid(value)) }
    static func decisionID(_ value: UInt8) -> DecisionID { DecisionID(uuid(value)) }
    static func effectID(_ value: UInt8) -> EffectID { EffectID(uuid(value)) }
    static func observationID(_ value: UInt8) -> ObservationID { ObservationID(uuid(value)) }
    static func sessionID(_ value: UInt8) -> JITSessionID { JITSessionID(uuid(value)) }

    static func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }
}

private actor DeveloperToolsPortFake: DeveloperToolsPort {
    let fixture: Fixture

    init(fixture: Fixture) { self.fixture = fixture }

    func prerequisites(_ request: JITRequest) async throws -> DeveloperPrerequisites {
        try fixture.prerequisites()
    }

    func prepareImage(_ target: DeveloperTarget) async throws -> DeveloperImagePlan {
        try fixture.imagePlan()
    }

    func submit(_ request: JITRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        try request.validateForSubmission(
            idempotencyKey: idempotencyKey,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            currentProcess: fixture.process,
            currentServices: fixture.services,
            at: fixture.now
        )
        return OperationHandle(operationID: fixture.operation.operationID, cursor: EventSequence(rawValue: 0))
    }

    func session(_ id: JITSessionID) async throws -> JITObservation {
        try JITObservation(
            sessionID: id,
            sessionGeneration: JITSessionGeneration(rawValue: 1),
            request: fixture.request,
            serviceGenerations: fixture.services,
            state: .attachmentAcknowledged(RedactedEvidence(level: .serviceAcknowledged)),
            observedAt: fixture.now,
            expiresAt: fixture.factExpiry
        )
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        try fixture.snapshot()
    }

    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition { .accepted }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        try fixture.recoveryPlan()
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}
private func isCodable<T>(_: T.Type) -> Bool { T.self is any Codable.Type }
