@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreSigningPrimitives
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

#if os(macOS)
@MainActor
final class BSTART0017Tests: XCTestCase {
    func testRealContainedSignerDeliversTheExactLocallyVerifiedNestedArtifact() async throws {
        let f = try await SigningTransactionFixture(nested: true)
        defer { f.remove() }
        let trace = SigningTrace()
        let policy = try VerificationPolicy(revision: 1)
        let workflow = LocalSigningAndNestedCode(clock: f.clock, current: { _ in f.plan.context }) {
            plan, stage, identity, requested in
            XCTAssertEqual(plan, f.plan)
            XCTAssertEqual(stage, f.stage)
            XCTAssertEqual(identity, f.identity)
            XCTAssertEqual(requested, policy)
            return try await f.sign(trace: trace)
        }
        let result = try await workflow.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
        XCTAssertEqual(trace.paths(), ["Payload/Demo.app/Frameworks/Child.framework/Child", "Payload/Demo.app/Demo"])
        XCTAssertEqual(result.profileBindings, f.plan.profileBindings)
        XCTAssertEqual(result.verificationReport?.requiredDimensions, VerificationDimension.mandatoryLocal)
        XCTAssertTrue(result.isLocallyVerified)
        XCTAssertFalse(result.verificationReport?.findings.contains {
            ($0.dimension == .externalTrust || $0.dimension == .deviceAcceptance) && $0.status == .passed
        } ?? true)
        let original = try await f.readOriginal()
        XCTAssertEqual(original, f.originalBytes)
    }

    func testStaleContextAndExpiredLeaseRefuseToEnterTheContainedSigner() async throws {
        let f = try await SigningTransactionFixture()
        defer { f.remove() }
        let policy = try VerificationPolicy(revision: 1)
        let changed = try changedContext(f.plan.context)
        let unreachable: LocalSigningAndNestedCode.Sign = { _, _, _, _ in
            XCTFail("Signing must stay outside the owner boundary")
            throw CocoaError(.fileWriteUnknown)
        }
        let stale = LocalSigningAndNestedCode(clock: f.clock, current: { _ in changed }, sign: unreachable)
        let expired = LocalSigningAndNestedCode(clock: DeadlineClock(instant: f.stage.deadline.instant),
            current: { _ in f.plan.context }, sign: unreachable)
        await expect(.staleGeneration, certainty: .unavailable) {
            _ = try await stale.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
        }
        await expect(.deadlineExceeded, certainty: .unavailable) {
            _ = try await expired.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await stale.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
        }
        await expect(.cancelled, certainty: .cancelled) { _ = try await cancelled.value }
        let revision = try await f.store.revision(for: f.plan.context.scope, generations: f.plan.context.generations)
        XCTAssertEqual(revision, f.expected)
    }

    func testUnverifiedOutputAndWrongPolicyCannotBecomeASuccessfulDelivery() async throws {
        let f = try await SigningTransactionFixture()
        defer { f.remove() }
        let policy = try VerificationPolicy(revision: 1)
        let otherPolicy = try VerificationPolicy(revision: 2)
        let real = try await f.sign(trace: SigningTrace())
        let verified = try XCTUnwrap(real.verificationReport)
        let misbound = try real.recording(VerificationReport(artifact: real.artifact, policy: otherPolicy, findings: verified.findings))
        let missing = try SigningArtifact(id: real.id, artifact: real.artifact, plan: f.plan)
        for result in [misbound, missing] {
            let workflow = LocalSigningAndNestedCode(clock: f.clock, current: { _ in f.plan.context }) { _, _, _, _ in result }
            await expect(.integrityFailure, certainty: .unknown) {
                _ = try await workflow.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
            }
        }
    }

    func testGenerationLostDuringOwnerDeliveryRequiresRecovery() async throws {
        let f = try await SigningTransactionFixture()
        defer { f.remove() }
        let changed = try changedContext(f.plan.context)
        let state = SigningDeliveryContext(f.plan.context)
        let policy = try VerificationPolicy(revision: 1)
        let trace = SigningTrace()
        let workflow = LocalSigningAndNestedCode(clock: f.clock, current: { _ in await state.current }) { _, _, _, _ in
            let result = try await f.sign(trace: trace)
            await state.use(changed)
            return result
        }
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await workflow.sign(f.plan, stage: f.stage, identity: f.identity, policy: policy)
        }
        XCTAssertEqual(trace.paths(), ["Payload/Demo.app/Demo"])
        let original = try await f.readOriginal()
        XCTAssertEqual(original, f.originalBytes)
    }

    func testContainedSignerTreatsAuthorityLossAfterTheDurableWriteAsUncertain() async throws {
        let f = try await SigningTransactionFixture()
        defer { f.remove() }
        let changed = try changedContext(f.plan.context)
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await f.sign(trace: SigningTrace(), current: { _ in
                let revision = try await f.store.revision(for: f.plan.context.scope, generations: f.plan.context.generations)
                return revision == f.expected ? f.plan.context : changed
            })
        }
        let committed = try await f.store.revision(for: f.plan.context.scope, generations: f.plan.context.generations)
        XCTAssertNotEqual(committed, f.expected)
        let original = try await f.readOriginal()
        XCTAssertEqual(original, f.originalBytes)
    }

    func testIndependentVerificationAcceptsBothSignedSlicesOfFat32AndFat64() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        let signer = FixtureCMS(existing: fixture.root, team: fixture.team)
        var x86Pages = Data(fixture.executable.prefix(8_192))
        x86Pages.replaceSubrange(4..<12, with: [7, 0, 0, 1, 3, 0, 0, 0])
        let x86 = try signer.executable(identifier: fixture.identifier, info: fixture.info,
            seal: fixture.seal, withEntitlements: true, preparedPages: x86Pages).bytes
        let validator = try MachOValidation(maximumBytes: 65_536, maximumRecords: 32)
        let main = try XCTUnwrap(fixture.manifest.targets.first { $0.kind == .mainApplication })
        let approvals = [main.path: SignedBundleExpectations.Approval(identifier: fixture.identifier,
            entitlements: fixture.entitlements,
            profileDigest: .init(digest: try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: fixture.profile)))),
            profileUUID: fixture.profileUUID)]
        let expectations = SignedBundleExpectations(manifest: fixture.manifest, approvals: approvals,
            certificate: fixture.certificate, team: fixture.team)
        let policy = try VerificationPolicy(revision: 1)
        for wide in [false, true] {
            let bytes = universal(arm: fixture.executable, x86: x86, wide: wide)
            let layout = try validator.inspect(bytes)
            XCTAssertEqual(layout.format, wide ? .fat64 : .fat32)
            XCTAssertEqual(layout.slices.map(\.cpuType), [0x0100000c, 0x01000007])
            XCTAssertTrue(layout.slices.allSatisfy { $0.signature != nil })
            try fixture.write(bytes, at: "Demo")
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
            let candidate = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
                byteCount: UInt64(bytes.count), manifestID: fixture.manifest.id, storageReferenceID: UUID())
            let report = try expectations.verify(at: fixture.root.appendingPathComponent("candidate"),
                candidate: candidate, policy: policy, check: {})
            XCTAssertEqual(report.artifactID, candidate.id)
            XCTAssertTrue(report.satisfiesPolicy, "Both independently signed slices must pass the complete local policy")
        }
    }

    private func universal(arm: Data, x86: Data, wide: Bool) -> Data {
        let slices: [(cpu: UInt32, subtype: UInt32, offset: Int, bytes: Data)] = [
            (0x0100000c, 0, 16_384, arm), (0x01000007, 3, 32_768, x86),
        ]
        var result = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { result.append(contentsOf: $0) }
        }
        append(UInt32(wide ? 0xcafebabf : 0xcafebabe))
        append(UInt32(slices.count))
        for slice in slices {
            append(slice.cpu)
            append(slice.subtype)
            if wide {
                append(UInt64(slice.offset))
                append(UInt64(slice.bytes.count))
                append(UInt32(14))
                append(UInt32(0))
            } else {
                append(UInt32(slice.offset))
                append(UInt32(slice.bytes.count))
                append(UInt32(14))
            }
        }
        for slice in slices {
            result.append(Data(count: slice.offset - result.count))
            result.append(slice.bytes)
        }
        return result
    }

    private func changedContext(_ original: FrozenContext) throws -> FrozenContext {
        try FrozenContext(operationID: original.operationID, scope: original.scope, configurationRevision: .init(rawValue: 2),
            generations: original.generations, deadline: original.deadline, interactionPolicy: original.interactionPolicy,
            planDigests: original.planDigests)
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty,
                        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed signing refusal", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.classification.effectCertainty, certainty, file: file, line: line)
            if certainty == .unknown {
                XCTAssertEqual(failure.classification.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch {
            XCTFail("Expected typed signing failure", file: file, line: line)
        }
    }
}

private struct DeadlineClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}

private actor SigningDeliveryContext {
    private(set) var current: FrozenContext
    init(_ initial: FrozenContext) { current = initial }
    func use(_ next: FrozenContext) { current = next }
}
#endif
