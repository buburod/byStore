@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

final class BSTVAL0022Tests: XCTestCase {
    func testUnavailableDeveloperModeAndKilledProcessStopBeforeServer() async throws {
        for kind in [DeveloperPrerequisiteKind.developerModeEnabled, .applicationRunning] {
            try await withT12Fixture { f, store in
                let facts = try f.prerequisites.facts.map { value in
                    try DeveloperPrerequisiteFact(kind: value.kind, state: value.kind == kind ? .notSatisfied : value.state,
                        observationID: value.observationID, evidence: value.evidence, generations: value.generations,
                        process: value.process, service: value.service, observedAt: value.observedAt, expiresAt: value.expiresAt)
                }
                let prerequisites = try DeveloperPrerequisites(request: f.request, capability: f.prerequisites.capability, facts: facts)
                let wire = T12Response()
                await typed(.unavailable) {
                    _ = try await f.client(store, wire).submit(f.request, selectedPeer: f.peer, prerequisites: prerequisites,
                        initial: f.initial, idempotencyKey: f.initial.plan.requestID)
                }
                let calls = await wire.count()
                XCTAssertEqual(calls, 0)
            }
        }
    }

    func testWrongPIDAndConfigurationCannotBeReboundToOldRequest() async throws {
        for wrongPID in [true, false] {
            try await withT12Fixture { f, store in
                let wire = T12Response()
                let p = f.request.process
                let different = try JITProcessIdentity(deviceID: p.deviceID, application: p.application,
                    snapshot: .init(bundleID: p.snapshot.bundleID, processID: p.processID + 1,
                        generation: p.deviceGeneration, evidence: .init(level: .independentlyObserved)),
                    processStartObservationID: p.processStartObservationID, processGeneration: p.processGeneration)
                let client = f.client(store, wire, current: {
                    .init(identity: f.identity, scope: f.initial.scope, generations: f.initial.generations,
                        configurationRevision: .init(rawValue: wrongPID ? 1 : 2), osMajorVersion: 17,
                        process: wrongPID ? different : p, services: [], sessionGeneration: .init(rawValue: 1))
                })
                await typed(.staleGeneration) { _ = try await f.submit(client) }
                let calls = await wire.count()
                XCTAssertEqual(calls, 0)
            }
        }
    }

    func testCancelledAdmissionHasNoRequestAndNoPartialProjection() async throws {
        try await withT12Fixture { f, store in
            let wire = T12Response()
            let client = f.client(store, wire)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.submit(client)
            }
            await typed(.cancelled) { _ = try await task.value }
            let calls = await wire.count()
            XCTAssertEqual(calls, 0)
        }
    }

    func testDurableStoreFailureCannotBeMistakenForAcknowledgedDelivery() async throws {
        try await withT12Fixture { f, store in
            let wire = T12Response()
            await store.armFaultForTesting(.saveFailedBeforeCommit)
            await typed(.persistenceFailure) { _ = try await f.submit(f.client(store, wire)) }
            let calls = await wire.count()
            XCTAssertEqual(calls, 0)
        }
    }

    func testPersonalizedImagesRequireDistinctTrustcacheManifestAndExactOS() async throws {
        try await withT12Fixture { f, _ in
            let image = try T12Images(f)
            let choice = try image.selection()
            XCTAssertEqual(choice.target, image.target)
            XCTAssertEqual(choice.operatingSystemBuild, f.identity.operatingSystemBuild)
            XCTAssertThrowsError(try image.selection(build: "UNRELATED-BUILD"))
            XCTAssertThrowsError(try image.selection(architecture: "x86_64"))
            XCTAssertThrowsError(try image.selection(alias: true))
            XCTAssertThrowsError(try image.plan(manifest: nil))
            XCTAssertThrowsError(try image.plan(trustcache: nil))
        }
    }

    func testImageHashAndExternalTrustAreBothRequired() async throws {
        let artifact = try T12Images.artifact(44)
        let dimensions = Set(VerificationDimension.allCases)
        let report = try VerificationReport(artifact: artifact.reference,
            policy: .init(revision: 1, requiredDimensions: dimensions), findings: dimensions.map {
                try .init(dimension: $0, status: .passed,
                          evidence: .init(level: $0 == .externalTrust ? .serviceAcknowledged : .cryptographicallyVerified))
            })
        XCTAssertThrowsError(try DeveloperImageArtifact(reference: artifact.reference, verification: report))
        let source = AcquisitionSource.remote(try XCTUnwrap(URL(string: "https://private-image.example.test/image")))
        let wrong = try SHA256Digest(bytes: Data(repeating: 45, count: 32))
        XCTAssertThrowsError(try DeveloperImageOrigin(source: source,
            evidence: .init(level: .cryptographicallyVerified, expectedDigest: artifact.digest.digest, actualDigest: wrong),
            expectedDigest: artifact.digest))
        let http = AcquisitionSource.remote(try XCTUnwrap(URL(string: "http://private-image.example.test/image")))
        XCTAssertThrowsError(try DeveloperImageOrigin(source: http,
            evidence: .init(level: .cryptographicallyVerified, expectedDigest: artifact.digest.digest, actualDigest: artifact.digest.digest),
            expectedDigest: artifact.digest))
    }

    func testPlaintextAndCredentialledOriginsCannotBypassExplicitConsent() async throws {
        for url in ["https://user:private-token@example.test", "https://example.test/?private-token", "file:///private"] {
            XCTAssertThrowsError(try JITServerOrigin(XCTUnwrap(URL(string: url))))
        }
        try await withT12Fixture { f, _ in
            let old = f.request
            let origin = try JITServerOrigin(XCTUnwrap(URL(string: "http://example.test")))
            XCTAssertThrowsError(try JITRequest(context: old.context, application: old.application, process: old.process,
                protocolKind: old.protocolKind, executionPath: .server(origin), consent: nil, interactionPolicy: .foreground,
                capabilityRequest: old.capabilityRequest, requiredServices: old.requiredServices))
        }
    }

    func testActualOutcomesAndThrownFailuresDoNotDisclosePrivateSentinels() async throws {
        try await withT12Fixture { f, store in
            let wire = T12Response(body: Data("private-token invalid payload".utf8))
            let result = try await f.submit(f.client(store, wire))
            for text in [String(describing: result), String(reflecting: result)] {
                XCTAssertFalse(text.contains("private-token"))
                XCTAssertFalse(text.contains(f.peer.liveIdentifier.rawValue))
                XCTAssertFalse(text.contains(f.initial.operationID.rawValue.uuidString))
            }
            guard case .reconciliationRequired(_, let primary, _) = result else { return XCTFail("No typed uncertainty") }
            XCTAssertEqual(primary.effectCertainty, .unknown)
        }
    }

    private func typed(_ code: FailureCode, _ call: () async throws -> Void,
                       file: StaticString = #filePath, line: UInt = #line) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let error as Failure { XCTAssertEqual(error.code, code, file: file, line: line) }
        catch { XCTFail("Untyped failure", file: file, line: line) }
    }
}

private struct T12Images {
    let image: DeveloperImageArtifact
    let trustcache: DeveloperImageArtifact
    let manifest: DeveloperImageArtifact
    let target: DeveloperTarget
    let source = AcquisitionSource.remote(URL(string: "https://private-image.example.test/image")!)

    init(_ f: T12Fixture) throws {
        image = try Self.artifact(11)
        trustcache = try Self.artifact(12)
        manifest = try Self.artifact(13)
        let cap = f.request.capabilityRequest
        target = try .init(identity: f.identity, architecture: .init("arm64"), personalization: .required,
            capabilityRequest: .init(target: cap.target, capability: .developerImageQuery, key: cap.key, context: cap.context))
    }

    static func artifact(_ value: UInt8) throws -> DeveloperImageArtifact {
        let hash = try SHA256Digest(bytes: Data(repeating: value, count: 32))
        let ref = try ArtifactRef(id: .init(digest: .init(digest: hash), kind: .init("fixture-\(value)")),
                                  byteCount: 128, storageReferenceID: UUID())
        let dimensions = VerificationDimension.allCases
        let report = try VerificationReport(artifact: ref, policy: .init(revision: 1, requiredDimensions: Set(dimensions)),
            findings: dimensions.map { try .init(dimension: $0, status: .passed, evidence: .init(level: .cryptographicallyVerified)) })
        return try DeveloperImageArtifact(reference: ref, verification: report)
    }

    func asset(_ ref: DeveloperImageArtifact) throws -> DdiAcquisition.Asset {
        let context = target.capabilityRequest.context
        let spec = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: ref.digest.digest)),
            operation: context.operation, scope: context.scope, generations: context.generations, source: source,
            expectedDigest: ref.digest, expectedByteCount: ref.reference.byteCount, deadline: context.deadline)
        let origin = try DeveloperImageOrigin(source: source, evidence: .init(level: .cryptographicallyVerified,
            expectedDigest: ref.digest.digest, actualDigest: ref.digest.digest), expectedDigest: ref.digest)
        return try .init(input: spec, origin: origin)
    }

    func selection(build: String? = nil, architecture: String = "arm64", alias: Bool = false) throws -> DdiAcquisition.Selection {
        try .init(target: target, operatingSystemMajor: 17, operatingSystemBuild: build ?? target.operatingSystemBuild,
            architecture: .init(architecture),
            inputs: .personalized(image: asset(image), trustcache: asset(trustcache), manifest: asset(alias ? trustcache : manifest)))
    }

    func plan(trustcache: DeveloperImageArtifact? = nil, manifest: DeveloperImageArtifact? = nil) throws -> DeveloperImagePlan {
        let input = try asset(image)
        return try .init(target: target, acquisition: input.input, origin: input.origin, image: image,
            trustcache: trustcache, manifest: manifest, operatingSystemBuild: target.operatingSystemBuild,
            architecture: target.architecture, personalization: .required)
    }
}
