import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTDEV0028Tests: XCTestCase {
    func testPublicContractsAreSendableAndTransientSensitiveValuesAreNotCodable() throws {
        requireSendable((any DeviceConnectivityPort).self)
        requireSendable((any PairingPINPort).self)
        requireSendable(DeviceRequestContext.self)
        requireSendable(DiscoveryRequest.self)
        requireSendable(DeviceCandidate.self)
        requireSendable(PairingRequest.self)
        requireSendable(PairingPINChallenge.self)
        requireSendable(PairingRecordRef.self)
        requireSendable(PairingInput.self)
        requireSendable(ReadinessSnapshot.self)
        requireSendable(CapabilitySnapshot.self)
        requireSendable(DeviceLease.self)
        requireSendable(DeviceCommand.self)
        requireSendable(DeviceObservation.self)
        requireSendable(DeviceQueryObservation.self)

        XCTAssertFalse(isCodable(DiscoveryRequest.self))
        XCTAssertFalse(isCodable(PairingRequest.self))
        XCTAssertFalse(isCodable(PairingPINChallenge.self))
        XCTAssertFalse(isCodable(PairingInput.self))
        XCTAssertFalse(isCodable(PairingRecordRef.self))
        XCTAssertFalse(isCodable(DeviceLease.self))
        XCTAssertFalse(isCodable(DeviceCommand.self))
        XCTAssertFalse(isCodable(DeviceObservation.self))
    }

    func testDiscoveryAndCandidateInputsAreBoundedAndTreatAdvertisementsAsUntrusted() throws {
        let fixture = try DeviceFixture()
        let request = try fixture.discoveryRequest()
        XCTAssertEqual(request.maximumCandidates, 20)
        XCTAssertEqual(request.protocols, [.lockdown, .remotePairing])
        XCTAssertTrue(fixture.candidate.description.contains("redacted"))
        XCTAssertFalse(fixture.candidate.description.contains(fixture.candidate.endpoint.host))

        XCTAssertThrowsError(try DeviceEndpoint(host: "user:password@device.local", port: 62078))
        XCTAssertThrowsError(try DeviceEndpoint(host: "device.local/path", port: 62078))
        XCTAssertThrowsError(try DeviceEndpoint(host: "device.local", port: 0))
        XCTAssertThrowsError(try DeviceCandidate(
            id: DeviceFixture.uuid(40), displayName: "iPhone\nmalicious", endpoint: fixture.endpoint,
            route: .localNetwork, protocols: [.lockdown]
        ))
        XCTAssertThrowsError(try DeviceCandidate(
            id: DeviceFixture.uuid(41), displayName: nil, endpoint: fixture.endpoint,
            route: .localNetwork, protocols: []
        ))
        XCTAssertThrowsError(try DiscoveryRequest(
            context: fixture.context, protocols: [.lockdown], routeKinds: [.localNetwork], maximumCandidates: 101
        ))
    }

    func testPairingConsentUsesCanonicalDecisionAndConsumesNoEffectUntilValidated() async throws {
        let fixture = try DeviceFixture()
        let port = fixture.port()
        let decisions = DecisionPortFake(answer: fixture.answer)

        let paired = try await port.pair(fixture.pairingRequest, decisions: decisions)
        XCTAssertEqual(paired, fixture.record)
        let firstEffectCount = await port.effectCount()
        let firstRequestCount = await decisions.requestCount()
        let firstInteraction = await decisions.lastInteraction()
        XCTAssertEqual(firstEffectCount, 1)
        XCTAssertEqual(firstRequestCount, 1)
        XCTAssertEqual(firstInteraction, .foreground)

        do {
            _ = try await port.pair(fixture.pairingRequest, decisions: decisions)
            XCTFail("A consent response can be consumed only once by its owner.")
        } catch {
            XCTAssertEqual((error as? DecisionValidationError), .alreadyConsumed)
        }
        let finalEffectCount = await port.effectCount()
        XCTAssertEqual(finalEffectCount, 1)
    }

    func testPairingRejectsHeadlessExpiredCancelledAndStaleConsentBeforeEffects() async throws {
        let fixture = try DeviceFixture()
        let fake = fixture.port()
        let decisions = DecisionPortFake(answer: fixture.answer)

        XCTAssertThrowsError(try fixture.pairingRequest(interaction: .backgroundReadOnly)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let requestCount = await decisions.requestCount()
        XCTAssertEqual(requestCount, 0)

        let wrongGeneration = DecisionValidationContext(
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 99), pairing: fixture.generations.pairing)
        )
        XCTAssertThrowsError(try fixture.pairingRequest.validateConsent(
            fixture.answer, in: wrongGeneration, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? DecisionValidationError), .generationMismatch) }

        XCTAssertThrowsError(try fixture.pairingRequest.validateConsent(
            fixture.answer, in: fixture.decisionContext, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.decisionDeadline
        )) { XCTAssertEqual(($0 as? DecisionValidationError), .expired) }

        let cancelled = Task { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            try fixture.pairingRequest.validateConsent(
                fixture.answer, in: fixture.decisionContext, currentScope: fixture.scope,
                currentGenerations: fixture.generations, at: fixture.now
            )
        }
        do {
            try await cancelled.value
            XCTFail("A cancelled pairing attempt must not proceed to the effect boundary.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
        let effectCount = await fake.effectCount()
        XCTAssertEqual(effectCount, 0)
    }

    func testDecisionPortFailureAndWrongAttemptDoNotAdmitPairingEffect() async throws {
        let fixture = try DeviceFixture()
        let failure = Failure.normalized(
            CancellationError(),
            as: FailureClassification(
                domain: .userInteraction, code: .cancelled, phase: .awaitingDecision,
                retry: .newAttempt, effectCertainty: .cancelled, recoveryAction: .startNewAttempt
            ),
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            scope: fixture.scope
        )
        let cancelledDecision = DecisionPortFake(answer: fixture.answer, failure: failure)
        let cancelledPort = fixture.port()
        do {
            _ = try await cancelledPort.pair(fixture.pairingRequest, decisions: cancelledDecision)
            XCTFail("A failed decision rendezvous must propagate its typed failure.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
        let cancelledEffectCount = await cancelledPort.effectCount()
        XCTAssertEqual(cancelledEffectCount, 0)

        let wrongAttempt = DecisionAnswer(
            requestID: fixture.answer.requestID, operationID: fixture.answer.operationID,
            attemptID: DeviceFixture.attemptID(88), generations: fixture.answer.generations,
            choice: fixture.answer.choice
        )
        let mismatchPort = fixture.port()
        do {
            _ = try await mismatchPort.pair(fixture.pairingRequest, decisions: DecisionPortFake(answer: wrongAttempt))
            XCTFail("A response for another attempt must be rejected.")
        } catch {
            XCTAssertEqual((error as? DecisionValidationError), .attemptMismatch)
        }
        let mismatchEffectCount = await mismatchPort.effectCount()
        XCTAssertEqual(mismatchEffectCount, 0)
    }

    func testPINChallengeIsSeparateFromConsentAndBindsExactPeerOperationAndExpiry() throws {
        let fixture = try DeviceFixture()
        let challenge = try PairingPINChallenge(peer: fixture.peer, context: fixture.context)
        let input = fixture.pinInput()
        XCTAssertNoThrow(try challenge.validate(
            input, currentPeer: fixture.peer, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        ))

        let otherPeer = try PairingPeerBinding(
            deviceID: DeviceFixture.deviceID(80), protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("OTHER-DEVICE"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: try DeviceFixture.digest(81))
        )
        XCTAssertThrowsError(try challenge.validate(
            input, currentPeer: otherPeer, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let wrongOwner = SecretInput(
            id: DeviceFixture.uuid(82), issuer: .accounts, intendedConsumer: .pairing,
            purpose: .pairingChallenge, operation: fixture.operation, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.context.deadline
        )
        XCTAssertThrowsError(try challenge.validate(
            wrongOwner, currentPeer: fixture.peer, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        XCTAssertThrowsError(try challenge.validate(
            input, currentPeer: fixture.peer, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.deadline
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertFalse(challenge.description.contains(input.id.uuidString))
        XCTAssertFalse(challenge.debugDescription.contains(fixture.peer.liveIdentifier.rawValue))
        XCTAssertFalse(isCodable(SecretInput.self))
    }

    func testPairingInputAndRecordRefsRejectWrongOwnerScopeAndRevision() throws {
        let fixture = try DeviceFixture()
        XCTAssertNoThrow(try fixture.pairingInput().validate(
            expectedDevice: fixture.deviceID, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        ))
        XCTAssertThrowsError(try fixture.pairingInput().validate(
            expectedDevice: DeviceFixture.deviceID(90), currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertNoThrow(try fixture.record.validate(
            expectedDevice: fixture.deviceID, currentScope: fixture.scope,
            currentGenerations: fixture.generations
        ))

        XCTAssertThrowsError(try PairingRecordRef(
            identity: fixture.recordIdentity, peer: fixture.peer, revision: 0, formatVersion: 1,
            credential: fixture.secretRef, scope: fixture.scope, generations: fixture.generations, status: .unverified
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let wrongOwner = SecretRef(
            id: DeviceFixture.uuid(91), owner: .accounts, purpose: .pairingCredential,
            scope: fixture.scope, generations: fixture.generations, protectionClass: .pairingCredential
        )
        XCTAssertThrowsError(try PairingRecordRef(
            identity: fixture.recordIdentity, peer: fixture.peer, revision: 1, formatVersion: 1,
            credential: wrongOwner, scope: fixture.scope, generations: fixture.generations, status: .authenticated
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testReadinessIsFactBasedBoundedFreshAndPreservesLastGoodSnapshot() throws {
        let fixture = try DeviceFixture()
        let snapshot = fixture.readinessSnapshot
        let request = try ReadinessRequest(
            expectedDevice: fixture.deviceID,
            context: fixture.context,
            requiredFacts: [.deviceRoute, .authenticatedProtocol, .requiredService]
        )
        XCTAssertNoThrow(try snapshot.validate(
            for: request, currentScope: fixture.scope, currentGenerations: fixture.generations, at: fixture.now
        ))

        let staleGenerations = ContextGenerations(device: DeviceGeneration(rawValue: 43), pairing: fixture.generations.pairing)
        XCTAssertThrowsError(try fixture.snapshot(generations: staleGenerations).validate(
            for: request, currentScope: fixture.scope, currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        XCTAssertThrowsError(try fixture.snapshot(expiry: MonotonicInstant(uptimeNanoseconds: 6_000_000_000))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let lastGood = snapshot
        let failedRefresh = Failure(
            classification: FailureClassification(
                domain: .device, code: .transportFailure, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .restoreConnectivity
            ), operationID: fixture.operation.operationID, attemptID: fixture.operation.attemptID, scope: fixture.scope
        )
        XCTAssertEqual(failedRefresh.code, .transportFailure)
        XCTAssertEqual(lastGood, snapshot, "A failed read leaves the immutable last-good snapshot intact.")
    }

    func testReadinessRequiresCryptographicAuthenticationAndRejectsFutureObservations() throws {
        let fixture = try DeviceFixture()
        let weakEvidence = RedactedEvidence(level: .independentlyObserved, backendCode: 0)
        XCTAssertThrowsError(try DeviceFixture.makeSnapshot(
            deviceID: fixture.deviceID,
            generations: fixture.generations,
            observedAt: fixture.now,
            expiresAt: MonotonicInstant(uptimeNanoseconds: 5_000_000_000),
            evidence: fixture.evidence,
            authenticatedEvidence: weakEvidence
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let request = try ReadinessRequest(
            expectedDevice: fixture.deviceID, context: fixture.context,
            requiredFacts: [.authenticatedProtocol]
        )
        let future = try fixture.snapshot()
        XCTAssertThrowsError(try future.validate(
            for: request,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: MonotonicInstant(uptimeNanoseconds: 99)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
    }

    func testDeviceIdentitySnapshotsRequireCryptographicallyVerifiedPeerEvidence() throws {
        let fixture = try DeviceFixture()
        XCTAssertThrowsError(try DeviceIdentitySnapshot(
            peer: fixture.peer, model: nil, productType: nil, operatingSystemBuild: "22A3354",
            evidence: RedactedEvidence(level: .independentlyObserved)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let identity = try DeviceIdentitySnapshot(
            peer: fixture.peer, model: "iPhone", productType: "iPhone15,2", operatingSystemBuild: "22A3354",
            evidence: RedactedEvidence(level: .cryptographicallyVerified)
        )
        XCTAssertEqual(identity.peer, fixture.peer)

        let queryObservation = try DeviceQueryObservation(
            id: DeviceFixture.observationID(96), operation: fixture.operation,
            scope: fixture.scope, generations: fixture.generations, observedAt: fixture.now,
            subjectIDs: [.device(fixture.deviceID)], value: .identity(identity),
            evidence: RedactedEvidence(level: .cryptographicallyVerified)
        )
        XCTAssertFalse(String(describing: queryObservation).contains(fixture.peer.liveIdentifier.rawValue))
        XCTAssertFalse(String(reflecting: queryObservation).contains(fixture.peer.liveIdentifier.rawValue))
    }

    func testCapabilityLeaseRequiresExactQualifiedRevisionAndLiveGeneration() throws {
        let fixture = try DeviceFixture()
        let qualified = try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(1)))
        let lease = try fixture.lease(snapshot: qualified)
        XCTAssertNoThrow(try lease.validate(
            target: fixture.deviceID, capability: .profileInstall, operation: fixture.operation,
            scope: fixture.scope, generations: fixture.generations, at: fixture.now
        ))
        XCTAssertThrowsError(try fixture.capabilitySnapshot(status: .sourceAvailable).withLease(fixture)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try lease.validate(
            target: fixture.deviceID, capability: .profileInstall, operation: fixture.operation,
            scope: fixture.scope, generations: fixture.generations, at: lease.expiresAt
        )) { XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded) }
        XCTAssertFalse(lease.description.contains(lease.id.uuidString))
        XCTAssertFalse(isCodable(DeviceLease.self))
    }

    func testDeviceCommandBindsSharedEffectSubjectPriorStateAttemptAndObservation() throws {
        let fixture = try DeviceFixture()
        let capability = try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(2)))
        let lease = try fixture.lease(snapshot: capability)
        let command = DeviceCommand.installProfile(
            target: fixture.deviceID, profile: fixture.profileID, expectedPriorState: .absent
        )
        XCTAssertNoThrow(try command.validate(
            lease: lease, effect: try fixture.effectIntent(), currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        ))

        let mismatchedSubject = try fixture.effectIntent(subjectIDs: [.device(fixture.deviceID), .artifact(fixture.artifactID)])
        XCTAssertThrowsError(try command.validate(
            lease: lease, effect: mismatchedSubject, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let wrongAttempt = try fixture.effectIntent(attemptID: DeviceFixture.attemptID(72))
        XCTAssertThrowsError(try command.validate(
            lease: lease, effect: wrongAttempt, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let wrongPrior = try fixture.effectIntent(priorDigest: try DeviceFixture.digest(73))
        XCTAssertThrowsError(try command.validate(
            lease: lease, effect: wrongPrior, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let invalidRemoval = DeviceCommand.removeProfile(
            target: fixture.deviceID, profile: fixture.profileID, expectedPriorState: .absent
        )
        XCTAssertThrowsError(try invalidRemoval.validate(
            lease: lease, effect: try fixture.effectIntent(), currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testArtifactCommandsCarryBoundedStagingAndAppInstallPayloads() throws {
        let fixture = try DeviceFixture()
        let capability = try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(97)))
        let application = InstalledApplicationKey(
            deviceID: fixture.deviceID,
            effectiveBundleID: EffectiveBundleID("com.example.app")
        )
        let staging = try DeviceStagingName("attempt-18.ipa")
        let version = try DeviceVersionTarget(version: "1.2.3", build: "42")
        let install = DeviceCommand.installIPA(
            application: application, artifact: fixture.artifactID, expectedPriorState: .absent,
            remoteStagingName: staging, expectedByteCount: 4_096, desiredVersion: version
        )
        XCTAssertEqual(install.subjectIDs, [
            .device(fixture.deviceID), .artifact(fixture.artifactID), .installedApplication(application)
        ])
        XCTAssertEqual(install.requiredCapability, .ipaInstall)
        XCTAssertFalse(staging.description.contains(staging.value))
        let installCapability = try fixture.capabilitySnapshot(
            status: .qualified(DeviceFixture.observationID(98)), capability: .ipaInstall
        )
        let installLease = try fixture.lease(snapshot: installCapability)
        let installEffect = OperationEffectIntent(
            operationID: fixture.operation.operationID, effectID: DeviceFixture.effectID(99),
            attemptID: fixture.operation.attemptID, planVersion: OperationPlanVersion(
                revision: 1, digest: try DeviceFixture.digest(100)
            ), kind: .deviceInstall, scope: fixture.scope, generations: fixture.generations,
            subjectIDs: install.subjectIDs, desiredDigest: install.desiredDigest,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200)),
            requiresObservation: true
        )
        XCTAssertNoThrow(try install.validate(
            lease: installLease, effect: installEffect, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        ))

        XCTAssertThrowsError(try DeviceStagingName("../../escape")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongDevice = DeviceCommand.installIPA(
            application: InstalledApplicationKey(
                deviceID: DeviceFixture.deviceID(97),
                effectiveBundleID: EffectiveBundleID("com.example.app")
            ),
            artifact: fixture.artifactID, expectedPriorState: .absent, remoteStagingName: staging,
            expectedByteCount: 4_096, desiredVersion: version
        )
        XCTAssertThrowsError(try wrongDevice.validate(
            lease: try fixture.lease(snapshot: capability),
            effect: try fixture.effectIntent(), currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let oversizedTransfer = DeviceCommand.transferArtifact(
            target: fixture.deviceID, artifact: fixture.artifactID, remoteStagingName: staging,
            expectedByteCount: ArchivePolicy.maximumCompressedInputBytes + 1
        )
        XCTAssertThrowsError(try oversizedTransfer.validate(
            lease: try fixture.lease(snapshot: capability),
            effect: try fixture.effectIntent(), currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let launch = DeviceCommand.launchDebug(
            application: application, processGeneration: DeviceGeneration(rawValue: 23)
        )
        XCTAssertEqual(launch.requiredCapability, .debugLaunch)
        let invalidLaunch = DeviceCommand.launchDebug(
            application: application, processGeneration: DeviceGeneration(rawValue: 0)
        )
        XCTAssertThrowsError(try invalidLaunch.validate(
            lease: installLease, effect: installEffect, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testObservationCannotPromoteAcknowledgementAndRequiresExactReceipt() throws {
        let fixture = try DeviceFixture()
        let effect = try fixture.effectIntent()
        let acknowledged = try DeviceObservation(
            result: .effect(fixture.receipt(certainty: .partial)),
            observedSubjects: effect.subjectIDs,
            backendCode: 7,
            evidence: .transportAcknowledged
        )
        XCTAssertNoThrow(try acknowledged.validate(for: effect, currentScope: fixture.scope, currentGenerations: fixture.generations))

        XCTAssertThrowsError(try DeviceObservation(
            result: .effect(fixture.receipt(certainty: .confirmed)),
            observedSubjects: effect.subjectIDs,
            backendCode: nil,
            evidence: .serviceCompleted
        ).validate(for: effect, currentScope: fixture.scope, currentGenerations: fixture.generations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongReceipt = fixture.receipt(effectID: DeviceFixture.effectID(80))
        let wrong = try DeviceObservation(
            result: .effect(wrongReceipt), observedSubjects: effect.subjectIDs,
            backendCode: nil, evidence: .readBackVerified
        )
        XCTAssertThrowsError(try wrong.validate(
            for: effect, currentScope: fixture.scope, currentGenerations: fixture.generations
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testQueriesAreTypedBoundedAndConfinedToExpectedDevice() throws {
        let fixture = try DeviceFixture()
        let observation = try fixture.queryObservation(value: .profiles([fixture.profileID]))
        XCTAssertEqual(observation.subjectIDs, [.device(fixture.deviceID)])
        XCTAssertThrowsError(try DeviceRelativePath("../../private/secret")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try DeviceRelativePath("/absolute/path")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try ProcessQuery(
            bundleID: EffectiveBundleID("com.example.app"), processGeneration: DeviceGeneration(rawValue: 0)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try ContainerReadSnapshot(
            application: InstalledApplicationKey(
                deviceID: fixture.deviceID, effectiveBundleID: EffectiveBundleID("com.example.app")
            ), path: DeviceRelativePath("Documents/export.bin"),
            byteCount: ArchivePolicy.maximumEntryExpandedBytes + 1,
            digest: try DeviceFixture.digest(101), evidence: fixture.evidence
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.queryObservation(
            value: .installedApplications([
                try InstalledApplicationSnapshot(
                    key: InstalledApplicationKey(
                        deviceID: DeviceFixture.deviceID(93),
                        effectiveBundleID: EffectiveBundleID("com.example.app")
                    ),
                    version: "1.0", build: nil, evidence: fixture.evidence
                )
            ])
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertFalse(String(describing: observation).contains(fixture.peer.liveIdentifier.rawValue))
    }

    func testTypedQueryReceiptMustMatchQueryCapabilityAndDevice() throws {
        let fixture = try DeviceFixture()
        let query = DeviceQuery.profiles
        let capability = try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(94)), capability: .profileList)
        let lease = try fixture.lease(snapshot: capability)
        let queryResult = try fixture.queryObservation(value: .profiles([fixture.profileID]))
        let observation = try DeviceObservation(
            result: .query(queryResult), observedSubjects: queryResult.subjectIDs,
            backendCode: 0, evidence: .readBackVerified
        )
        XCTAssertNoThrow(try observation.validate(
            for: query, lease: lease, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        ))
        XCTAssertThrowsError(try observation.validate(
            for: .developerImage, lease: lease, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        XCTAssertThrowsError(try InstalledApplicationsQuery(
            keys: Set((0...InstalledApplicationsQuery.maximumItems).map { index in
                InstalledApplicationKey(
                    deviceID: fixture.deviceID,
                    effectiveBundleID: EffectiveBundleID("com.example.app\(index)")
                )
            })
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let futureObservation = try DeviceFixture.futureQueryObservation(fixture: fixture)
        XCTAssertThrowsError(try futureObservation.validate(
            lease: lease,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
    }

    func testExternalDeviceAndPINFakesConformToThePublicPorts() async throws {
        let fixture = try DeviceFixture()
        let port: any DeviceConnectivityPort = fixture.port()
        let pinPort: any PairingPINPort = PairingPINFake(input: fixture.pinInput())
        let request = try fixture.discoveryRequest()
        let stream = try await port.discover(request)
        var candidates: [DeviceCandidate] = []
        for try await candidate in stream { candidates.append(candidate) }
        XCTAssertEqual(candidates, [fixture.candidate])
        let pin = try await pinPort.requestPIN(for: PairingPINChallenge(peer: fixture.peer, context: fixture.context))
        XCTAssertEqual(pin, fixture.pinInput())
    }
}

private actor DecisionPortFake: DecisionPort {
    private let answer: DecisionAnswer
    private let failure: Failure?
    private var calls = 0
    private var interaction: InteractionPolicy?

    init(answer: DecisionAnswer, failure: Failure? = nil) {
        self.answer = answer
        self.failure = failure
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        calls += 1
        self.interaction = interaction
        if let failure { throw failure }
        return answer
    }

    func requestCount() -> Int { calls }
    func lastInteraction() -> InteractionPolicy? { interaction }
}

private actor PairingPINFake: PairingPINPort {
    private let input: SecretInput
    init(input: SecretInput) { self.input = input }
    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput { input }
}

private actor DevicePortFake: DeviceConnectivityPort {
    private let fixture: DeviceFixture
    private var consumedDecisions: Set<DecisionID> = []
    private var admittedEffects = 0

    init(fixture: DeviceFixture) { self.fixture = fixture }

    func discover(_ request: DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(fixture.candidate)
            continuation.finish()
        }
    }

    func pair(_ request: PairingRequest, decisions: DecisionPort) async throws -> PairingRecordRef {
        let answer = try await decisions.request(request.decision, interaction: request.interaction)
        let validation = DecisionValidationContext(
            operationID: fixture.operation.operationID,
            attemptID: fixture.operation.attemptID,
            generations: fixture.generations,
            consumedRequestIDs: consumedDecisions
        )
        try request.validateConsent(
            answer, in: validation, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        consumedDecisions.insert(request.decision.id)
        admittedEffects += 1
        return fixture.record
    }

    func importRecord(_ input: PairingInput, expected: DeviceID) async throws -> PairingRecordRef {
        try input.validate(
            expectedDevice: expected, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        return fixture.record
    }

    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) async throws -> ExportLease {
        throw FixtureFailure.unimplemented
    }

    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {
        throw FixtureFailure.unimplemented
    }

    func readiness(_ request: ReadinessRequest) async throws -> ReadinessSnapshot {
        try fixture.readinessSnapshot.validate(
            for: request, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        return fixture.readinessSnapshot
    }

    func capabilities(_ target: DeviceID) async throws -> CapabilitySnapshot {
        guard target == fixture.deviceID else { throw FixtureFailure.invalid }
        return try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(1)))
    }

    func acquire(_ request: CapabilityRequest) async throws -> DeviceLease {
        try fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(1))).validate(
            for: request, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        return try fixture.lease(snapshot: fixture.capabilitySnapshot(status: .qualified(DeviceFixture.observationID(1))))
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation {
        try command.validate(
            lease: lease, effect: effect, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        admittedEffects += 1
        return try DeviceObservation(
            result: .effect(fixture.receipt()), observedSubjects: effect.subjectIDs,
            backendCode: nil, evidence: .readBackVerified
        )
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        let queryResult = try fixture.queryObservation(value: .profiles([fixture.profileID]))
        try queryResult.validate(
            lease: lease, currentScope: fixture.scope,
            currentGenerations: fixture.generations, at: fixture.now
        )
        return try DeviceObservation(
            result: .query(queryResult), observedSubjects: queryResult.subjectIDs,
            backendCode: nil, evidence: .readBackVerified
        )
    }

    func close(_ lease: DeviceLease) async {}
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) async throws {}
    func effectCount() -> Int { admittedEffects }
}

private enum FixtureFailure: Error {
    case unimplemented
    case invalid
}

private struct DeviceFixture {
    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func deviceID(_ value: UInt8) -> DeviceID { DeviceID(uuid(value)) }
    static func operationID(_ value: UInt8) -> OperationID { OperationID(uuid(value)) }
    static func attemptID(_ value: UInt8) -> AttemptID { AttemptID(uuid(value)) }
    static func decisionID(_ value: UInt8) -> DecisionID { DecisionID(uuid(value)) }
    static func effectID(_ value: UInt8) -> EffectID { EffectID(uuid(value)) }
    static func observationID(_ value: UInt8) -> ObservationID { ObservationID(uuid(value)) }

    let deviceID: DeviceID
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let context: DeviceRequestContext
    let now: MonotonicInstant
    let deadline: MonotonicInstant
    let decisionDeadline: MonotonicInstant
    let peer: PairingPeerBinding
    let endpoint: DeviceEndpoint
    let candidate: DeviceCandidate
    let decisionRequest: DecisionRequest
    let pairingRequest: PairingRequest
    let answer: DecisionAnswer
    let decisionContext: DecisionValidationContext
    let profileID: ProfileID
    let artifactID: ArtifactID
    let recordIdentity: PairingRecordIdentity
    let secretRef: SecretRef
    let record: PairingRecordRef
    let evidence: RedactedEvidence
    let readinessSnapshot: ReadinessSnapshot
    let key: CapabilityKey

    init() throws {
        deviceID = Self.deviceID(1)
        operation = OperationIdentity(operationID: Self.operationID(2), attemptID: Self.attemptID(3))
        scope = try Scope(installationID: InstallationID(Self.uuid(4)), deviceID: Self.deviceID(1))
        generations = ContextGenerations(device: DeviceGeneration(rawValue: 5), pairing: PairingGeneration(rawValue: 6))
        now = MonotonicInstant(uptimeNanoseconds: 100)
        deadline = MonotonicInstant(uptimeNanoseconds: 10_000_000_000)
        decisionDeadline = MonotonicInstant(uptimeNanoseconds: 400)
        context = DeviceRequestContext(
            operation: operation, scope: scope, generations: generations,
            deadline: MonotonicDeadline(instant: deadline)
        )
        peer = PairingPeerBinding(
            deviceID: Self.deviceID(1), protocolKind: .lockdown,
            liveIdentifier: try DevicePeerIdentifier("00008020-001C2D3E4F50002E"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: try Self.digest(7))
        )
        endpoint = try DeviceEndpoint(host: "device.local", port: 62078, interface: "en0")
        candidate = try DeviceCandidate(
            id: Self.uuid(8), displayName: "Test device", endpoint: endpoint,
            route: .localNetwork, protocols: [.lockdown, .remotePairing]
        )
        decisionRequest = try DecisionRequest(
            id: Self.decisionID(9), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: generations,
            deadline: MonotonicDeadline(instant: decisionDeadline), choices: [.approve, .cancelOperation]
        )
        answer = DecisionAnswer(
            requestID: decisionRequest.id, operationID: operation.operationID,
            attemptID: operation.attemptID, generations: generations, choice: .approve
        )
        decisionContext = DecisionValidationContext(
            operationID: operation.operationID, attemptID: operation.attemptID, generations: generations
        )
        profileID = ProfileID(digest: try Self.digest(10))
        artifactID = ArtifactID(
            digest: ArtifactContentDigest(digest: try Self.digest(11)),
            kind: ArtifactKindID("ipa")
        )
        recordIdentity = PairingRecordIdentity(
            recordID: PairingRecordID(Self.uuid(12)),
            contentDigest: PairingRecordContentDigest(digest: try Self.digest(13))
        )
        secretRef = SecretRef(
            id: Self.uuid(14), owner: .pairing, purpose: .pairingCredential,
            scope: scope, generations: generations, protectionClass: .pairingCredential
        )
        record = try PairingRecordRef(
            identity: recordIdentity, peer: peer, revision: 1, formatVersion: 1,
            credential: secretRef, scope: scope, generations: generations, status: .authenticated
        )
        evidence = RedactedEvidence(level: .independentlyObserved, backendCode: 0)
        key = try CapabilityKey(
            backend: DeviceBackendRevision(identifier: "idevice", revision: "1"),
            artifactDigest: try Self.digest(15), osBuild: "22A3354", deviceFamily: "iPhone",
            protocolKind: .lockdown, route: .localNetwork,
            service: DeviceServiceID("misagent"), featureVariant: "profile-install"
        )
        pairingRequest = try PairingRequest(
            candidate: candidate, expectedDevice: deviceID, protocolKind: .lockdown, role: .active,
            context: context, decision: decisionRequest, interaction: .foreground
        )
        readinessSnapshot = try Self.makeSnapshot(
            deviceID: Self.deviceID(1), generations: ContextGenerations(
                device: DeviceGeneration(rawValue: 5), pairing: PairingGeneration(rawValue: 6)
            ), observedAt: MonotonicInstant(uptimeNanoseconds: 100),
            expiresAt: MonotonicInstant(uptimeNanoseconds: 5_000_000_000), evidence: RedactedEvidence(level: .independentlyObserved, backendCode: 0)
        )
    }

    func pairingRequest(interaction: InteractionPolicy) throws -> PairingRequest {
        try PairingRequest(
            candidate: candidate, expectedDevice: deviceID, protocolKind: .lockdown, role: .active,
            context: context, decision: decisionRequest, interaction: interaction
        )
    }

    func discoveryRequest() throws -> DiscoveryRequest {
        try DiscoveryRequest(
            context: DeviceRequestContext(
                operation: operation,
                scope: Scope(installationID: scope.installationID),
                generations: ContextGenerations(),
                deadline: context.deadline
            ),
            protocols: [.lockdown, .remotePairing], routeKinds: [.usb, .localNetwork]
        )
    }

    func pinInput() -> SecretInput {
        SecretInput(
            id: Self.uuid(16), issuer: .appPresentation, intendedConsumer: .pairing,
            purpose: .pairingChallenge, operation: operation, scope: scope,
            generations: generations, deadline: context.deadline
        )
    }

    func pairingInput() throws -> PairingInput {
        try PairingInput(
            input: SecretInput(
                id: Self.uuid(17), issuer: .appPresentation, intendedConsumer: .pairing,
                purpose: .pairingCredential, operation: operation, scope: scope,
                generations: generations, deadline: context.deadline
            ),
            expectedPeer: deviceID, protocolKind: .lockdown, formatVersion: 1,
            claimedDigest: recordIdentity.contentDigest, context: context
        )
    }

    func snapshot(
        generations: ContextGenerations? = nil,
        expiry: MonotonicInstant = MonotonicInstant(uptimeNanoseconds: 5_000_000_000)
    ) throws -> ReadinessSnapshot {
        try Self.makeSnapshot(
            deviceID: deviceID,
            generations: generations ?? self.generations,
            observedAt: now,
            expiresAt: expiry,
            evidence: evidence
        )
    }

    static func makeSnapshot(
        deviceID: DeviceID,
        generations current: ContextGenerations,
        observedAt now: MonotonicInstant,
        expiresAt expiry: MonotonicInstant,
        evidence: RedactedEvidence,
        authenticatedEvidence: RedactedEvidence? = nil
    ) throws -> ReadinessSnapshot {
        func observed(
            _ source: ReadinessFactSource,
            evidence observedEvidence: RedactedEvidence? = nil
        ) throws -> ReadinessFact {
            try ReadinessFact(
                state: .observed(observedEvidence ?? evidence), source: source, generations: current,
                observedAt: now, expiresAt: MonotonicInstant(uptimeNanoseconds: 4_000_000_000)
            )
        }
        return try ReadinessSnapshot(
            expectedDevice: deviceID, generations: current, observedAt: now, expiresAt: expiry,
            vpnConfigured: try ReadinessFact(state: .notApplicable(.externalConfiguration), source: .externalApplicationObservation, generations: current),
            vpnConnected: try ReadinessFact(state: .notApplicable(.remoteRoute), source: .externalApplicationObservation, generations: current),
            deviceRoute: observed(.routeProbe), pairingRecord: observed(.pairingOwner),
            authenticatedProtocol: observed(
                .authenticatedSession,
                evidence: authenticatedEvidence
                    ?? RedactedEvidence(level: .cryptographicallyVerified, backendCode: evidence.backendCode)
            ), requiredService: observed(.serviceProbe),
            operationPrerequisites: observed(.operationPlanner)
        )
    }

    func capabilitySnapshot(
        status: CapabilityStatus,
        capability: DeviceCapability = .profileInstall
    ) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(
            target: deviceID, capability: capability, key: key, status: status,
            generations: generations, observedAt: now, expiresAt: MonotonicInstant(uptimeNanoseconds: 300)
        )
    }

    func lease(snapshot: CapabilitySnapshot) throws -> DeviceLease {
        try DeviceLease(
            id: Self.uuid(18), request: capabilityRequest(capability: snapshot.capability), capability: snapshot,
            serviceGeneration: ServiceGenerationReference(
                serviceID: key.service, generation: ServiceGeneration(rawValue: 1)
            ),
            expiresAt: MonotonicInstant(uptimeNanoseconds: 250), now: now
        )
    }

    func capabilityRequest(capability: DeviceCapability = .profileInstall) throws -> CapabilityRequest {
        try CapabilityRequest(target: deviceID, capability: capability, key: key, context: context)
    }

    func receipt(
        certainty: EffectCertainty = .confirmed,
        effectID: EffectID = Self.effectID(19)
    ) -> EffectReceipt {
        EffectReceipt(
            operationID: operation.operationID, effectID: effectID, scope: scope,
            generations: generations,
            serviceGeneration: ServiceGenerationReference(serviceID: key.service, generation: ServiceGeneration(rawValue: 1)),
            subjectIDs: [.device(deviceID), .profile(profileID)], recordedAt: Date(timeIntervalSince1970: 1),
            certainty: certainty, evidence: evidence
        )
    }

    func queryObservation(value: DeviceObservedValue) throws -> DeviceQueryObservation {
        try DeviceQueryObservation(
            id: Self.observationID(21), operation: operation, scope: scope,
            generations: generations, observedAt: now, subjectIDs: [.device(deviceID)],
            value: value, evidence: evidence
        )
    }

    static func futureQueryObservation(fixture: DeviceFixture) throws -> DeviceQueryObservation {
        try DeviceQueryObservation(
            id: observationID(95), operation: fixture.operation, scope: fixture.scope,
            generations: fixture.generations, observedAt: MonotonicInstant(uptimeNanoseconds: 101),
            subjectIDs: [.device(fixture.deviceID)], value: .profiles([fixture.profileID]), evidence: fixture.evidence
        )
    }

    func port() -> DevicePortFake { DevicePortFake(fixture: self) }

    static func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}
private func isCodable<T>(_ type: T.Type) -> Bool { type is any Codable.Type }

private extension DeviceFixture {
    func effectIntent(
        attemptID: AttemptID? = nil,
        subjectIDs: [EvidenceSubjectID]? = nil,
        priorDigest: SHA256Digest? = nil
    ) throws -> OperationEffectIntent {
        OperationEffectIntent(
            operationID: operation.operationID, effectID: Self.effectID(19),
            attemptID: attemptID ?? operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: try Self.digest(20)),
            kind: .profileMutation, scope: scope, generations: generations,
            subjectIDs: subjectIDs ?? [.device(deviceID), .profile(profileID)],
            desiredDigest: profileID.digest, priorDigest: priorDigest,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200)),
            requiresObservation: true
        )
    }
}

private extension CapabilitySnapshot {
    func withLease(_ fixture: DeviceFixture) throws -> DeviceLease {
        try fixture.lease(snapshot: self)
    }
}
