import ByStoreDomain
import struct CryptoKit.SHA256
import Foundation
import XCTest
@testable import ByStoreInfrastructure

final class BSTDEV0035Tests: XCTestCase {
    func testSelectedMinimuxerPortDeliversAuthorizedReadsAndWrites() async throws {
        for capability in [DeviceCapability.appContainerRead, .appContainerWrite] {
            let fixture = try ContainerFixture(capability)
            let backend = try await fixture.selectedGateway()
            let lease = try await backend.acquire(fixture.binding.request)
            let observation: DeviceObservation
            if capability == .appContainerRead {
                observation = try await backend.observe(fixture.query, lease: lease)
            } else {
                observation = try await backend.perform(fixture.command, lease: lease, effect: fixture.effect)
            }
            XCTAssertEqual(observation.evidence, .readBackVerified)
            XCTAssertEqual(observation.observedSubjects, [.device(lease.target), .installedApplication(fixture.binding.application)])
            await backend.close(lease)
            XCTAssertEqual(fixture.peer.operations.filter { $0 == "close" }.count, 1)
            XCTAssertTrue(fixture.peer.unrelatedUntouched)
        }
    }

    func testReadBindsTheExactFileAndUsesBoundedChunks() async throws {
        let fixture = try ContainerFixture(.appContainerRead)
        let adapter = try await fixture.adapter()
        let observation = try await adapter.observe(fixture.query, lease: fixture.binding.lease)
        guard case .query(let read) = observation.result, case .applicationContainer(let result) = read.value else {
            return XCTFail("Expected exact container observation")
        }
        XCTAssertEqual(observation.evidence, .readBackVerified)
        XCTAssertEqual(result.application, fixture.binding.application)
        XCTAssertEqual(result.path, fixture.binding.path)
        XCTAssertEqual(result.byteCount, UInt64(fixture.original.count))
        XCTAssertEqual(result.digest, try fixture.digest(fixture.original))
        XCTAssertEqual(read.scope, fixture.binding.lease.scope)
        XCTAssertEqual(read.generations, fixture.binding.lease.generations)
        XCTAssertEqual(fixture.peer.readSizes, [64 * 1024, 17, 1])
        XCTAssertEqual(fixture.peer.operations, ["open", "read", "read", "read", "close"])
        XCTAssertTrue(fixture.peer.lastGoodIntact(fixture.original))
        for diagnostic in [String(describing: observation), String(reflecting: fixture.binding)] {
            XCTAssertFalse(diagnostic.contains("private-fixture"))
        }
        let cleanup = await adapter.close()
        XCTAssertTrue(cleanup.failures.isEmpty)
        XCTAssertEqual(fixture.peer.operations.filter { $0 == "close" }.count, 1)
    }

    func testScopeCannotAuthorizeAnotherAppOnTheSameDevice() throws {
        XCTAssertThrowsError(try ContainerFixture(.appContainerRead, scopeApplicationMatches: false)) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testGeneralAFCDoesNotRegisterAsAHouseArrestService() throws {
        XCTAssertThrowsError(try ContainerFixture(.appContainerRead, serviceID: "com.apple.afc")) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testWrongBundlePathLeaseAndRootAreRejectedBeforeOpening() async throws {
        let fixture = try ContainerFixture(.appContainerRead)
        let adapter = try await fixture.adapter()
        await expect(.invalidInput) {
            _ = try await adapter.observe(.applicationContainerRead(fixture.otherApplication, fixture.binding.path),
                                          lease: fixture.binding.lease)
        }
        let alternate = try DeviceRelativePath("Documents/private-fixture-e\u{301}")
        await expect(.invalidInput) {
            _ = try await adapter.observe(.applicationContainerRead(fixture.binding.application, alternate),
                                          lease: fixture.binding.lease)
        }
        await expect(.staleGeneration) {
            _ = try await adapter.observe(fixture.query, lease: fixture.otherLease)
        }
        XCTAssertEqual(fixture.peer.operations, [])
        _ = await adapter.close()

        let otherRoot = try ContainerFixture(.appContainerRead)
        let nativeBinding = try otherRoot.replacingRoot(.documents)
        let differentRootAdapter = try await otherRoot.adapter(nativeBinding: nativeBinding)
        await expect(.staleGeneration) {
            _ = try await differentRootAdapter.observe(otherRoot.query, lease: otherRoot.binding.lease)
        }
        XCTAssertEqual(otherRoot.peer.operations, ["close"])
    }

    func testTraversalAndLinkResolutionFailWithoutTouchingOtherFiles() async throws {
        for path in ["/absolute", "../parent", "dir/../sibling", "dir//file", "./file", "dir\\file", "dir/"] {
            XCTAssertThrowsError(try DeviceRelativePath(path)) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            }
        }
        for scenario in [PeerFault.linkAtLeaf, .linkInParent] {
            let read = try ContainerFixture(.appContainerRead, fault: scenario)
            let reader = try await read.adapter()
            await expect(.integrityFailure) { _ = try await reader.observe(read.query, lease: read.binding.lease) }
            XCTAssertEqual(read.peer.operations, ["open", "close"])
            XCTAssertTrue(read.peer.lastGoodIntact(read.original))

            let write = try ContainerFixture(.appContainerWrite, fault: scenario)
            await verifyRejectedWrite(write, expected: .integrityFailure)
            XCTAssertEqual(write.peer.operations, ["stage", "close"])
        }
    }

    func testNoConfinedChannelReportsServiceUnavailable() async throws {
        let fixture = try ContainerFixture(.appContainerRead)
        let adapter = AppContainerAdapter<FixtureChannel>(
            binding: fixture.binding, channel: nil, current: { fixture.binding }, clock: fixture.clock
        )
        await expect(.unavailable) { _ = try await adapter.observe(fixture.query, lease: fixture.binding.lease) }
        XCTAssertEqual(fixture.peer.operations, [])
    }

    func testShortOversizedDisconnectedAndUnstableReadFailWithCleanup() async throws {
        let scenarios: [(PeerFault, FailureCode)] = [
            (.shortRead, .integrityFailure), (.oversizedRead, .integrityFailure),
            (.invalidLength, .integrityFailure), (.grewDuringRead, .integrityFailure),
            (.disconnectOnRead, .transportFailure)
        ]
        for (scenario, code) in scenarios {
            let fixture = try ContainerFixture(.appContainerRead, fault: scenario)
            let adapter = try await fixture.adapter()
            await expect(code) { _ = try await adapter.observe(fixture.query, lease: fixture.binding.lease) }
            XCTAssertEqual(fixture.peer.operations.last, "close")
            XCTAssertFalse(fixture.peer.operations.contains("promote"))
        }
    }

    func testReadCancellationAndExpiryPreventDelivery() async throws {
        let cancelled = try ContainerFixture(.appContainerRead)
        let cancelledAdapter = try await cancelled.adapter()
        let beforeOpen = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await cancelledAdapter.observe(cancelled.query, lease: cancelled.binding.lease)
        }
        await expect(.cancelled) { _ = try await beforeOpen.value }
        XCTAssertEqual(cancelled.peer.operations, [])
        _ = await cancelledAdapter.close()

        let fixture = try ContainerFixture(.appContainerRead)
        let gate = ContainerGate()
        let adapter = try await fixture.adapter(current: {
            if fixture.peer.readSizes.count == 1 { await gate.pause() }
            return fixture.binding
        })
        let task = Task { try await adapter.observe(fixture.query, lease: fixture.binding.lease) }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { _ = try await task.value }
        XCTAssertEqual(fixture.peer.operations, ["open", "read", "close"])

        let expired = try ContainerFixture(.appContainerRead)
        let expiredAdapter = try await expired.adapter()
        expired.clock.set(90)
        await expect(.deadlineExceeded) { _ = try await expiredAdapter.observe(expired.query, lease: expired.binding.lease) }
        XCTAssertEqual(expired.peer.operations, [])
        _ = await expiredAdapter.close()
    }

    func testRestoreAndMaintenanceUseExplicitProtectedInputAndIndependentReadback() async throws {
        for purpose in [AppContainerWriteInput.Purpose.restore, .maintenance] {
            let fixture = try ContainerFixture(.appContainerWrite)
            let authority = try fixture.writeAuthority(purpose: purpose)
            let adapter = try await fixture.adapter(writeAuthority: authority)
            let observation = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
            guard case .effect(let receipt) = observation.result else {
                return XCTFail("Expected the original effect receipt")
            }
            XCTAssertEqual(observation.evidence, .readBackVerified)
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(receipt.effectID, fixture.effect.effectID)
            XCTAssertEqual(receipt.operationID, fixture.effect.operationID)
            XCTAssertEqual(receipt.scope, fixture.effect.scope)
            XCTAssertEqual(receipt.generations, fixture.effect.generations)
            XCTAssertEqual(receipt.serviceGeneration, fixture.binding.lease.serviceGeneration)
            XCTAssertEqual(receipt.evidence.actualDigest, fixture.command.desiredDigest)
            XCTAssertEqual(fixture.peer.persisted, fixture.replacement)
            XCTAssertTrue(fixture.peer.unrelatedUntouched)
            XCTAssertEqual(fixture.peer.operations, ["stage", "write", "write", "promote", "open", "read", "read", "read", "close"])
            await expect(.staleGeneration) {
                _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
            }
            XCTAssertEqual(fixture.peer.operations.filter { $0 == "promote" }.count, 1)
        }
    }

    func testMissingWrongAndExpiredWriteAuthorityCannotStageOrSubmit() async throws {
        let missing = try ContainerFixture(.appContainerWrite)
        let adapter = try await missing.adapter()
        await expect(.userRejected) {
            _ = try await adapter.perform(missing.command, lease: missing.binding.lease, effect: missing.effect)
        }
        XCTAssertEqual(missing.peer.operations, ["close"])

        for fault in [InputFault.sameDeviceWrongInstallation, .wrongOwner, .wrongDigest, .expiredLease] {
            let fixture = try ContainerFixture(.appContainerWrite)
            let authority = try fixture.writeAuthority(inputFault: fault)
            let adapter = try await fixture.adapter(writeAuthority: authority)
            await expect(fault == .expiredLease ? .deadlineExceeded : .userRejected) {
                _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
            }
            XCTAssertEqual(fixture.peer.operations, ["close"])
            XCTAssertTrue(fixture.peer.lastGoodIntact(fixture.original))
        }
    }

    func testRevocationAtFinalOwnerCheckPreventsPromotion() async throws {
        let fixture = try ContainerFixture(.appContainerWrite)
        let consent = TestConsent()
        let authority = try fixture.writeAuthority(consent: consent)
        let adapter = try await fixture.adapter(writeAuthority: authority, current: {
            if fixture.peer.operations.filter({ $0 == "write" }).count == 2 { consent.observeStagedFile() }
            return fixture.binding
        })
        await expect(.userRejected) {
            _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
        }
        XCTAssertFalse(fixture.peer.operations.contains("promote"))
        XCTAssertTrue(fixture.peer.lastGoodIntact(fixture.original))
    }

    func testDeadlineDuringFinalConsentValidationPreventsPromotion() async throws {
        let fixture = try ContainerFixture(.appContainerWrite)
        let authority = try fixture.writeAuthority(onRevalidate: { fixture.clock.set(80) })
        await verifyRejectedWrite(fixture, expected: .deadlineExceeded, authority: authority)
        XCTAssertFalse(fixture.peer.operations.contains("promote"))
    }

    func testStagingFailuresAndChangedPriorPreserveLastGood() async throws {
        let cases: [(PeerFault, FailureCode)] = [
            (.shortWrite, .integrityFailure), (.disconnectOnWrite, .transportFailure),
            (.changedPrior, .staleGeneration)
        ]
        for (fault, expected) in cases {
            let fixture = try ContainerFixture(.appContainerWrite, fault: fault)
            await verifyRejectedWrite(fixture, expected: expected)
            XCTAssertEqual(fixture.peer.operations.contains("promote"), fault == .changedPrior)
        }

        for fault in [InputFault.shortRead, .differentBytes, .storageFailure] {
            let fixture = try ContainerFixture(.appContainerWrite)
            let authority = try fixture.writeAuthority(inputFault: fault)
            await verifyRejectedWrite(fixture, expected: fault == .storageFailure ? .persistenceFailure : .integrityFailure,
                                      authority: authority)
            XCTAssertFalse(fixture.peer.operations.contains("promote"))
        }
    }

    func testMidstreamCancellationAndReplacementGenerationNeverReachPromotion() async throws {
        let cancelled = try ContainerFixture(.appContainerWrite)
        let gate = ContainerGate()
        let grant = try cancelled.writeAuthority(beforeRead: { offset in if offset > 0 { await gate.pause() } })
        let adapter = try await cancelled.adapter(writeAuthority: grant)
        let task = Task { try await adapter.perform(cancelled.command, lease: cancelled.binding.lease, effect: cancelled.effect) }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { _ = try await task.value }
        XCTAssertEqual(cancelled.peer.operations, ["stage", "write", "close"])
        XCTAssertTrue(cancelled.peer.lastGoodIntact(cancelled.original))

        let replaced = try ContainerFixture(.appContainerWrite)
        let otherGeneration = try replaced.replacingRoot(.container, nextGeneration: true)
        let replacementAdapter = try await replaced.adapter(writeAuthority: try replaced.writeAuthority(), current: {
            replaced.peer.operations.contains("write") ? otherGeneration : replaced.binding
        })
        await expect(.staleGeneration) {
            _ = try await replacementAdapter.perform(replaced.command, lease: replaced.binding.lease, effect: replaced.effect)
        }
        XCTAssertEqual(replaced.peer.operations, ["stage", "write", "close"])
        XCTAssertTrue(replaced.peer.lastGoodIntact(replaced.original))
    }

    func testAcknowledgementWithoutMatchingReadbackRetainsOriginalUnknownEffect() async throws {
        for fault in [PeerFault.disconnectOnRead, .differentReadBack] {
            let fixture = try ContainerFixture(.appContainerWrite, fault: fault)
            let adapter = try await fixture.adapter(writeAuthority: try fixture.writeAuthority())
            let observed = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
            guard case .effect(let receipt) = observed.result else { return XCTFail("Expected receipt") }
            XCTAssertEqual(receipt.effectID, fixture.effect.effectID)
            XCTAssertEqual(receipt.serviceGeneration, fixture.binding.lease.serviceGeneration)
            XCTAssertEqual(observed.evidence, .transportAcknowledged)
            XCTAssertEqual(receipt.certainty, .unknown)
            XCTAssertNil(receipt.evidence.actualDigest)
            XCTAssertTrue(fixture.peer.unrelatedUntouched)
        }

        let fixture = try ContainerFixture(.appContainerWrite)
        let replacement = try fixture.replacingRoot(.container, nextGeneration: true)
        let adapter = try await fixture.adapter(writeAuthority: try fixture.writeAuthority(), current: {
            fixture.peer.operations.contains("promote") ? replacement : fixture.binding
        })
        let observed = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
        guard case .effect(let receipt) = observed.result else { return XCTFail("Expected original receipt") }
        XCTAssertEqual(receipt.certainty, .unknown)
        XCTAssertEqual(receipt.serviceGeneration, fixture.binding.lease.serviceGeneration)
        XCTAssertEqual(fixture.peer.operations.filter { $0 == "open" }.count, 0)
    }

    func testLostPromotionReplyRequiresReconciliationAndPreventsReplay() async throws {
        let fixture = try ContainerFixture(.appContainerWrite, fault: .lostPromotionReply)
        let adapter = try await fixture.adapter(writeAuthority: try fixture.writeAuthority())
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
        }
        await expect(.staleGeneration) {
            _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
        }
        XCTAssertEqual(fixture.peer.operations.filter { $0 == "promote" }.count, 1)
        XCTAssertEqual(fixture.peer.persisted, fixture.replacement)
        XCTAssertTrue(fixture.peer.unrelatedUntouched)
    }

    func testCleanupFailureStaysSeparateFromPrimaryAndRetainsLastGood() async throws {
        let fixture = try ContainerFixture(.appContainerWrite, fault: .shortWrite, cleanupFails: true)
        let adapter = try await fixture.adapter(writeAuthority: try fixture.writeAuthority())
        await expect(.integrityFailure) {
            _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
        }
        let cleanup = await adapter.cleanup
        XCTAssertEqual(cleanup?.failures.map(\.code), [.backendFailure])
        XCTAssertTrue(fixture.peer.lastGoodIntact(fixture.original))

        let reader = try ContainerFixture(.appContainerRead, cleanupFails: true)
        let readerAdapter = try await reader.adapter()
        await expect(.backendFailure) { _ = try await readerAdapter.observe(reader.query, lease: reader.binding.lease) }

        let written = try ContainerFixture(.appContainerWrite, cleanupFails: true)
        let writer = try await written.adapter(writeAuthority: try written.writeAuthority())
        let observation = try await writer.perform(written.command, lease: written.binding.lease, effect: written.effect)
        let writerCleanup = await writer.cleanup
        XCTAssertEqual(observation.evidence, .readBackVerified)
        XCTAssertEqual(writerCleanup?.failures.map(\.code), [.backendFailure])
    }

    private func verifyRejectedWrite(
        _ fixture: ContainerFixture, expected: FailureCode, authority: AppContainerWriteAuthority? = nil
    ) async {
        do {
            let adapter = try await fixture.adapter(writeAuthority: authority ?? fixture.writeAuthority())
            await expect(expected) {
                _ = try await adapter.perform(fixture.command, lease: fixture.binding.lease, effect: fixture.effect)
            }
        } catch { XCTFail("Fixture setup failed: \(error)") }
        XCTAssertTrue(fixture.peer.lastGoodIntact(fixture.original))
        XCTAssertEqual(fixture.peer.operations.last, "close")
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty? = nil,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let certainty { XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line) }
            for text in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(text.contains("private-fixture"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected typed Failure, received \(type(of: error))", file: file, line: line)
        }
    }
}

private enum PeerFault: Equatable {
    case none, linkAtLeaf, linkInParent, shortRead, oversizedRead, invalidLength, grewDuringRead, disconnectOnRead,
         shortWrite, disconnectOnWrite, changedPrior, differentReadBack, lostPromotionReply
}

private enum InputFault: Equatable {
    case none, sameDeviceWrongInstallation, wrongOwner, wrongDigest, expiredLease, shortRead, differentBytes, storageFailure
}

private struct ContainerFixture: Sendable {
    let binding: AppContainerBinding
    let otherApplication: InstalledApplicationKey
    let otherLease: DeviceLease
    let command: DeviceCommand
    let effect: EffectIntent
    let clock = ContainerClock()
    let original = Data(repeating: 0x41, count: 64 * 1024 + 17)
    let replacement = Data(repeating: 0x42, count: 64 * 1024 + 21)
    let peer: ContainerPeer

    var query: DeviceQuery { .applicationContainerRead(binding.application, binding.path) }

    init(_ capability: DeviceCapability, fault: PeerFault = .none, cleanupFails: Bool = false,
         scopeApplicationMatches: Bool = true, serviceID: String = "com.apple.mobile.house_arrest") throws {
        let device = DeviceID(rawValue: UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init(rawValue: "example.private-fixture.first"))
        otherApplication = InstalledApplicationKey(deviceID: device,
            effectiveBundleID: .init(rawValue: "example.private-fixture.other"))
        let scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device,
                              appID: .installed(scopeApplicationMatches ? app : otherApplication))
        let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations,
                                           deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let artifact = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let service = DeviceServiceID(rawValue: serviceID)
        let serviceGeneration = ServiceGenerationReference(serviceID: service, generation: .init(rawValue: 1))
        let deviceScope = try Scope(installationID: scope.installationID, deviceID: device)
        let session = NativeSessionBinding(
            scope: scope, id: UUID(), configuration: .init(scope: deviceScope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1),
            backendArtifact: artifact
        )
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: artifact,
            osBuild: "fixture-build", deviceFamily: "fixture-family", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "confined-file-fixture")
        let request = try CapabilityRequest(target: device, capability: capability, key: key, context: context)
        let snapshot = try Self.qualification(request)
        let expires = MonotonicInstant(uptimeNanoseconds: 90)
        let lease = try DeviceLease(id: UUID(), request: request, capability: snapshot,
                                    serviceGeneration: serviceGeneration, expiresAt: expires, now: clock.now())
        otherLease = try DeviceLease(id: UUID(), request: request, capability: snapshot,
                                     serviceGeneration: serviceGeneration, expiresAt: expires, now: clock.now())
        binding = try AppContainerBinding(
            request: request, lease: lease, native: .init(deviceID: device, generations: generations,
                                                           serviceGeneration: serviceGeneration, session: session),
            application: app, root: .container, path: DeviceRelativePath("Documents/private-fixture-é")
        )
        let originalDigest = try SHA256Digest(bytes: Data(SHA256.hash(data: original)))
        let replacementDigest = try SHA256Digest(bytes: Data(SHA256.hash(data: replacement)))
        let command = DeviceCommand.writeApplicationContainer(application: app, path: binding.path,
            expectedPriorState: .present(revision: 1, digest: originalDigest), desiredDigest: replacementDigest,
            expectedByteCount: UInt64(replacement.count))
        self.command = command
        effect = EffectIntent(operationID: operation.operationID, effectID: .init(rawValue: UUID()),
            attemptID: operation.attemptID, planVersion: .init(revision: 1, digest: artifact), kind: .other,
            scope: scope, generations: generations, subjectIDs: command.subjectIDs,
            desiredDigest: replacementDigest, priorDigest: originalDigest,
            deadline: .init(instant: .init(uptimeNanoseconds: 80)), requiresObservation: true)
        peer = ContainerPeer(original: original, fault: fault, cleanupFails: cleanupFails)
    }

    private static func qualification(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: UUID())), generations: request.context.generations,
            observedAt: .init(uptimeNanoseconds: 1), expiresAt: .init(uptimeNanoseconds: 95))
    }

    func replacingRoot(_ root: AppContainerRoot, nextGeneration: Bool = false) throws -> AppContainerBinding {
        let service = binding.lease.serviceGeneration
        let changed = nextGeneration
            ? ServiceGenerationReference(serviceID: service.serviceID, generation: .init(rawValue: 2)) : service
        let lease = try DeviceLease(id: binding.lease.id, request: binding.request,
            capability: Self.qualification(binding.request), serviceGeneration: changed,
            expiresAt: binding.lease.expiresAt, now: clock.now())
        return try AppContainerBinding(request: binding.request, lease: lease,
            native: .init(deviceID: lease.target, generations: lease.generations, serviceGeneration: changed,
                          session: binding.native.session),
            application: binding.application, root: root, path: binding.path)
    }

    func digest(_ value: Data) throws -> SHA256Digest { try SHA256Digest(bytes: Data(SHA256.hash(data: value))) }

    func adapter(
        nativeBinding: AppContainerBinding? = nil, writeAuthority: AppContainerWriteAuthority? = nil,
        current: (@Sendable () async throws -> AppContainerBinding)? = nil
    ) async throws -> AppContainerAdapter<FixtureChannel> {
        let executor = try NativeBlockingExecutor(deviceID: binding.lease.target)
        let channel = FixtureChannel(binding: nativeBinding ?? binding, peer: peer)
        let resource = await NativeHandleOwner.acquire(
            context: binding.native, executor: executor, deadline: binding.request.context.deadline, clock: clock,
            allocator: NativeHandleAllocator(allocate: { .success(channel) }, release: { $0.peer.close() })
        )
        switch resource {
        case .failed(let primary, _): throw primary
        case .acquired(let owner):
            return AppContainerAdapter(binding: binding, channel: owner, current: current ?? { binding },
                writeAuthority: writeAuthority, clock: clock, recordedAt: { Date(timeIntervalSince1970: 1000) })
        }
    }

    func selectedGateway() async throws -> MinimuxerAdapter {
        let request = binding.request
        let lease = binding.lease
        let session = try XCTUnwrap(binding.native.session)
        let fingerprint = PublicKeyFingerprint(digest: session.backendArtifact)
        let peer = try PairingPeerBinding(deviceID: lease.target, protocolKind: request.key.protocolKind,
            liveIdentifier: DevicePeerIdentifier("private-fixture-peer"), publicKeyFingerprint: fingerprint)
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential,
            scope: session.configuration.scope, generations: lease.generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(
            identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: session.backendArtifact)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential,
            scope: session.configuration.scope, generations: lease.generations, status: .authenticated
        )
        let selection = try IDevicePairingSelection(request: request.context, record: record,
                                                    session: session, serviceGeneration: lease.serviceGeneration)
        let adapter = try await adapter(writeAuthority: request.capability == .appContainerWrite ? writeAuthority() : nil)
        let service = SelectedContainerPort(binding: binding, adapter: adapter)
        let preferred = try IDeviceBackend(revision: request.key.backend, artifact: session.backendArtifact,
            session: session, generations: lease.generations, servicePort: service, current: { _ in selection },
            qualification: Self.qualification, drain: { _ in await adapter.close() })
        return MinimuxerAdapter(preferred: preferred, clock: clock)
    }

    func writeAuthority(
        purpose: AppContainerWriteInput.Purpose = .restore, inputFault: InputFault = .none,
        consent: TestConsent = TestConsent(), beforeRead: @escaping @Sendable (UInt64) async -> Void = { _ in },
        onRevalidate: @escaping @Sendable () -> Void = {}
    ) throws -> AppContainerWriteAuthority {
        let lease = binding.lease
        let root = UUID()
        let owner: ProtectedValueOwner = inputFault == .wrongOwner ? .accounts : purpose.owner
        let scope = inputFault == .sameDeviceWrongInstallation
            ? try Scope(installationID: .init(rawValue: UUID()), deviceID: lease.target) : lease.scope
        let input = try ProtectedFileReference(
            id: UUID(), rootID: root, owner: owner, operation: lease.operation, scope: scope,
            generations: lease.generations, digest: digest(inputFault == .wrongDigest ? original : replacement),
            byteCount: UInt64(replacement.count), revision: 1
        )
        let access = try FileScope(rootID: root, owner: purpose.owner, operation: lease.operation, scope: lease.scope,
            generations: lease.generations, allowedActions: [.read], deadline: effect.deadline)
        let readDeadline = inputFault == .expiredLease
            ? MonotonicDeadline(instant: .init(uptimeNanoseconds: 5)) : effect.deadline
        let readLease = try ProtectedFileReadLease(id: UUID(), file: input, deadline: readDeadline,
                                                   issuedAt: .init(uptimeNanoseconds: 1))
        return AppContainerWriteAuthority(claim: { request in
            guard request.binding == binding, request.command == command, request.effect == effect else {
                throw fixtureFailure(.userRejected)
            }
            return AppContainerWriteInput(purpose: purpose, lease: readLease, authorization: access, read: { offset, size in
                await beforeRead(offset)
                if inputFault == .storageFailure { throw fixtureFailure(.persistenceFailure) }
                if inputFault == .shortRead { return Data() }
                if inputFault == .differentBytes { return Data(repeating: 0x43, count: size) }
                return replacement.subdata(in: Int(offset)..<(Int(offset) + size))
            })
        }, revalidate: { request, used throws(Failure) in
            guard request.binding == binding, request.command == command, request.effect == effect, used.lease == readLease else {
                throw fixtureFailure(.userRejected)
            }
            try consent.check()
            onRevalidate()
        })
    }
}

private struct SelectedContainerPort: DeviceConnectivityPort {
    let binding: AppContainerBinding
    let adapter: AppContainerAdapter<FixtureChannel>

    func acquire(_ request: CapabilityRequest) throws -> DeviceLease {
        guard request == binding.request else { throw fixtureFailure(.unavailable) }
        return binding.lease
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        try await adapter.observe(query, lease: lease)
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation {
        try await adapter.perform(command, lease: lease, effect: effect)
    }

    func close(_ lease: DeviceLease) async {
        if lease == binding.lease { _ = await adapter.close() }
    }

    func discover(_ request: DiscoveryRequest) throws -> AsyncThrowingStream<DeviceCandidate, Error> { throw fixtureFailure(.unavailable) }
    func pair(_ request: PairingRequest, decisions: any DecisionPort) throws -> PairingRecordRef { throw fixtureFailure(.unavailable) }
    func importRecord(_ input: PairingInput, expected: DeviceID) throws -> PairingRecordRef { throw fixtureFailure(.unavailable) }
    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) throws -> ExportLease { throw fixtureFailure(.unavailable) }
    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) throws { throw fixtureFailure(.unavailable) }
    func readiness(_ request: ReadinessRequest) throws -> ReadinessSnapshot { throw fixtureFailure(.unavailable) }
    func capabilities(_ target: DeviceID) throws -> CapabilitySnapshot { throw fixtureFailure(.unavailable) }
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) throws { throw fixtureFailure(.unavailable) }
}

/// Controlled peer with one owned file, one private stage and an unrelated sentinel.
private struct FixtureChannel: ConfinedAppContainerChannel {
    let binding: AppContainerBinding
    let peer: ContainerPeer

    func openRegularFile() throws(Failure) -> UInt64 { try peer.open() }
    func read(maximumCount: Int) throws(Failure) -> Data { try peer.read(maximumCount) }
    func beginStagedReplacement() throws(Failure) { try peer.begin() }
    func write(_ chunk: Data) throws(Failure) -> Int { try peer.write(chunk) }
    func compareAndPromote(prior: DeviceExpectedPriorState, byteCount: UInt64,
                           digest: SHA256Digest) throws(Failure) -> AppContainerCommit {
        try peer.promote(prior: prior, byteCount: byteCount, digest: digest)
    }
}

private final class ContainerPeer: @unchecked Sendable {
    private struct State {
        var bytes: Data
        var unrelated = Data("private-fixture-unrelated".utf8)
        var staged = Data()
        var cursor = 0
        var operations: [String] = []
        var sizes: [Int] = []
        var revision: UInt64 = 1
    }

    private let fault: PeerFault
    private let cleanupFails: Bool
    private let lock = NSLock()
    private var state: State

    init(original: Data, fault: PeerFault, cleanupFails: Bool) {
        state = State(bytes: original)
        self.fault = fault
        self.cleanupFails = cleanupFails
    }

    var operations: [String] { lock.withLock { state.operations } }
    var readSizes: [Int] { lock.withLock { state.sizes } }
    var persisted: Data { lock.withLock { state.bytes } }
    var unrelatedUntouched: Bool { lock.withLock { state.unrelated == Data("private-fixture-unrelated".utf8) } }

    func lastGoodIntact(_ previous: Data) -> Bool {
        lock.withLock { state.bytes == previous && state.unrelated == Data("private-fixture-unrelated".utf8) }
    }

    func open() throws(Failure) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        state.operations.append("open")
        if fault == .linkAtLeaf || fault == .linkInParent { throw fixtureFailure(.integrityFailure) }
        state.cursor = 0
        return fault == .invalidLength ? ArchivePolicy.maximumEntryExpandedBytes + 1 : UInt64(state.bytes.count)
    }

    func read(_ size: Int) throws(Failure) -> Data {
        lock.lock()
        defer { lock.unlock() }
        state.operations.append("read")
        state.sizes.append(size)
        if fault == .disconnectOnRead { throw fixtureFailure(.transportFailure) }
        if fault == .shortRead { return Data() }
        if fault == .oversizedRead { return Data(repeating: 1, count: size + 1) }
        if state.cursor == state.bytes.count && fault == .grewDuringRead { return Data([0]) }
        let end = min(state.bytes.count, state.cursor + size)
        let result = state.bytes.subdata(in: state.cursor..<end)
        state.cursor = end
        return fault == .differentReadBack ? Data(repeating: 0x44, count: result.count) : result
    }

    func begin() throws(Failure) {
        lock.lock()
        defer { lock.unlock() }
        state.operations.append("stage")
        if fault == .linkAtLeaf || fault == .linkInParent { throw fixtureFailure(.integrityFailure) }
        state.staged = Data()
    }

    func write(_ chunk: Data) throws(Failure) -> Int {
        lock.lock()
        defer { lock.unlock() }
        state.operations.append("write")
        if fault == .disconnectOnWrite { throw fixtureFailure(.transportFailure) }
        if fault == .shortWrite {
            state.staged.append(chunk.dropLast())
            return chunk.count - 1
        }
        state.staged.append(chunk)
        return chunk.count
    }

    func promote(prior: DeviceExpectedPriorState, byteCount: UInt64,
                 digest: SHA256Digest) throws(Failure) -> AppContainerCommit {
        lock.lock()
        defer { lock.unlock() }
        state.operations.append("promote")
        let currentDigest = Data(SHA256.hash(data: state.bytes))
        guard fault != .changedPrior, case .present(let revision, let expected) = prior,
              revision == state.revision, expected?.bytes == currentDigest else { return .priorStateChanged }
        guard UInt64(state.staged.count) == byteCount, Data(SHA256.hash(data: state.staged)) == digest.bytes else {
            throw fixtureFailure(.integrityFailure)
        }
        state.bytes = state.staged
        state.staged = Data()
        state.revision += 1
        if fault == .lostPromotionReply { throw fixtureFailure(.transportFailure) }
        return .acknowledged
    }

    func close() -> Failure? {
        lock.withLock {
            state.operations.append("close")
            state.staged = Data()
            return cleanupFails ? fixtureFailure(.backendFailure, phase: .cleaning) : nil
        }
    }
}

private final class ContainerClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { tick = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
}

private final class TestConsent: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false
    private var checksAfterStaging = 0

    func observeStagedFile() {
        lock.withLock {
            checksAfterStaging += 1
            if checksAfterStaging == 2 { revoked = true }
        }
    }

    func check() throws(Failure) {
        let isRevoked = lock.withLock { revoked }
        guard !isRevoked else { throw fixtureFailure(.userRejected) }
    }
}

private actor ContainerGate {
    private var held: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            held = $0
            waiting?.resume()
            waiting = nil
        }
    }

    func wait() async {
        if held == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private func fixtureFailure(_ code: FailureCode, phase: FailurePhase = .observing) -> Failure {
    Failure(classification: FailureClassification(domain: .device, code: code, phase: phase,
        retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
}
