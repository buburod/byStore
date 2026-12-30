@_spi(PrivateStore) @testable import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

#if os(macOS)
@MainActor
final class BSTART0018Tests: XCTestCase {
    func testStoredIPAIsClosedAndIndependentlyReopenedBeforePromotion() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let io = IpaWriterFixture(fixture)
        let result = try await fixture.prepare(io, preferIPA: true, export: false)
        guard case .ipa(let lease) = result.transfer else { return XCTFail("Expected IPA transfer") }
        XCTAssertEqual(lease.artifact.id.digest, fixture.signed.artifact.id.digest)
        XCTAssertNotEqual(lease.artifact.storageReferenceID, fixture.signed.artifact.storageReferenceID)
        XCTAssertNil(result.exportableIPA)
        let calls = await io.calls
        XCTAssertEqual(calls, ["open", "close", "reopen", "promote"])
        try await fixture.assertOriginalUnchanged()
    }

    func testDirectoryTransferNeedsNoWriterWhenBothPreferencesAreOff() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let io = IpaWriterFixture(fixture)
        let result = try await fixture.prepare(io, preferIPA: false, export: false)
        guard case .applicationDirectory(let source) = result.transfer else {
            return XCTFail("Expected the separately leased app-directory transfer")
        }
        XCTAssertEqual(source, fixture.input)
        let calls = await io.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(result.exportableIPA)
    }

    func testExportPreferencePreservesDirectoryRouteAndUsesOnlyTheApprovedIPARecipient() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let io = IpaWriterFixture(fixture)
        let workflow = fixture.workflow(io)
        let result = try await fixture.prepare(io, preferIPA: false, export: true, workflow: workflow)
        guard case .applicationDirectory = result.transfer else { return XCTFail("The install route changed") }
        let exported = try XCTUnwrap(result.exportableIPA)
        let effect = EffectID(UUID())
        XCTAssertThrowsError(try ArtifactExportPolicy(recipientID: fixture.recipient, destination: .documentPicker,
            format: .ipa, explicitConsent: false, deadline: fixture.input.deadline))
        let wrongFormat = try ArtifactExportPolicy(recipientID: fixture.recipient, destination: .documentPicker,
            format: .applicationBundleArchive, explicitConsent: true, deadline: fixture.input.deadline)
        await expect(.userRejected) { _ = try await workflow.export(result, policy: wrongFormat, effect: effect) }
        let rightFormat = try ArtifactExportPolicy(recipientID: fixture.recipient, destination: .documentPicker,
            format: .ipa, explicitConsent: true, deadline: fixture.input.deadline)
        let receipt = try await workflow.export(result, policy: rightFormat, effect: effect)
        XCTAssertEqual(receipt.effectID, effect)
        XCTAssertEqual(receipt.subjectIDs, [.artifact(exported.artifact.id)])
        let calls = await io.calls
        XCTAssertEqual(calls, ["open", "close", "reopen", "promote", "export"])
        try await fixture.assertOriginalUnchanged()
    }

    func testAThrowingCloseAndInsufficientSpaceBothPreserveLastGood() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let close = IpaWriterFixture(fixture, fault: .close)
        await expect(.persistenceFailure) { _ = try await fixture.prepare(close, preferIPA: true, export: false) }
        let closeCalls = await close.calls
        XCTAssertEqual(closeCalls, ["open", "close", "discard"])
        let disk = IpaWriterFixture(fixture, fault: .diskFull)
        await expect(.persistenceFailure) { _ = try await fixture.prepare(disk, preferIPA: true, export: false) }
        let diskCalls = await disk.calls
        XCTAssertEqual(diskCalls, ["open"])
        try await fixture.assertOriginalUnchanged()
    }

    func testZIP32RefusesSentinelEntryCountsAndZIP64ReadbackWithoutFallback() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        for fault in [IpaWriterFixture.Fault.zip64, .zip32EntryLimit] {
            let io = IpaWriterFixture(fixture, fault: fault)
            await expect(.invalidInput) { _ = try await fixture.prepare(io, preferIPA: true, export: false) }
            let calls = await io.calls
            XCTAssertEqual(calls, ["open", "close", "reopen", "discard"])
        }
        let wide = IpaWriterFixture(fixture, fault: .zip64)
        let accepted = try await fixture.prepare(wide, preferIPA: true, export: false, width: .zip64Allowed)
        guard case .ipa = accepted.transfer else { return XCTFail("ZIP64 mode did not admit its checked readback") }
        let calls = await wide.calls
        XCTAssertEqual(calls, ["open", "close", "reopen", "promote"])
        try await fixture.assertOriginalUnchanged()
    }

    func testWrongReadbackCannotPromoteAndLostAuthorityAfterPromotionMustReconcile() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let wrong = IpaWriterFixture(fixture, fault: .wrongReadback)
        await expect(.integrityFailure) { _ = try await fixture.prepare(wrong, preferIPA: true, export: false) }
        let wrongCalls = await wrong.calls
        XCTAssertEqual(wrongCalls, ["open", "close", "reopen", "discard"])
        let interrupted = IpaWriterFixture(fixture, fault: .staleAfterPromotion)
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await fixture.prepare(interrupted, preferIPA: true, export: false)
        }
        let interruptedCalls = await interrupted.calls
        XCTAssertEqual(interruptedCalls, ["open", "close", "reopen", "promote"])
        try await fixture.assertOriginalUnchanged()
    }

    func testCancellationExpiredInputAndStaleContextDoNotOpenAWriter() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let io = IpaWriterFixture(fixture, fault: .staleBeforeOpen)
        await expect(.staleGeneration) { _ = try await fixture.prepare(io, preferIPA: true, export: false) }
        let config = try await fixture.configuration(preferIPA: true, export: false)
        let workflow = fixture.workflow(io)
        let suspended = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await workflow.prepare(fixture.signed, input: fixture.input, plan: fixture.signing.plan,
                configuration: config, width: .zip32, archive: ArchivePolicy(),
                verification: VerificationPolicy(revision: fixture.report.policyRevision))
        }
        await expect(.cancelled, certainty: .cancelled) { _ = try await suspended.value }
        let expired = fixture.workflow(io, clock: IpaDeadlineClock(instant: fixture.input.deadline.instant))
        await expect(.deadlineExceeded) { _ = try await fixture.prepare(io, preferIPA: true, export: false, workflow: expired) }
        let calls = await io.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testCancellationAfterCloseAndPartialHandoffRetainTheCorrectResources() async throws {
        let fixture = try await IpaFixture()
        defer { fixture.signing.remove() }
        let cancelled = IpaWriterFixture(fixture, fault: .cancelAfterClose)
        let job = Task { try await fixture.prepare(cancelled, preferIPA: true, export: false) }
        await expect(.cancelled, certainty: .cancelled) { _ = try await job.value }
        let cancelledCalls = await cancelled.calls
        XCTAssertEqual(cancelledCalls, ["open", "close", "discard"])

        let partial = IpaWriterFixture(fixture, fault: .partialHandoff)
        let workflow = fixture.workflow(partial)
        let preparation = try await fixture.prepare(partial, preferIPA: true, export: true, workflow: workflow)
        let policy = try ArtifactExportPolicy(recipientID: fixture.recipient, destination: .documentPicker,
            format: .ipa, explicitConsent: true, deadline: fixture.input.deadline)
        await expect(.unknownOutcome, certainty: .unknown) {
            _ = try await workflow.export(preparation, policy: policy, effect: EffectID(UUID()))
        }
        let partialCalls = await partial.calls
        XCTAssertEqual(partialCalls, ["open", "close", "reopen", "promote", "export"])
        try await fixture.assertOriginalUnchanged()
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable, operation: () async throws -> Void,
                        line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected typed refusal", line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-ipa-sentinel"), line: line)
            if certainty == .unknown { XCTAssertEqual(failure.recoveryAction, .reconcileEffect, line: line) }
        } catch { XCTFail("Expected Failure, got \(type(of: error))", line: line) }
    }
}

private struct IpaFixture: Sendable {
    let signing: SigningTransactionFixture
    let signed: SigningArtifact
    let input: ArtifactLease
    let bytes: Data
    let report: VerificationReport
    let recipient = UUID()

    init() async throws {
        let signing = try await SigningTransactionFixture()
        self.signing = signing
        do {
            signed = try await signing.sign(trace: SigningTrace())
            report = try XCTUnwrap(signed.verificationReport)
            let context = signing.plan.context
            input = try ArtifactLease(id: UUID(), artifact: signed.artifact, operation: signing.plan.operation,
                scope: context.scope, generations: context.generations, deadline: signing.stage.deadline,
                issuedAt: signing.clock.now())
            let file = try await signing.owner.historical(
                .artifactOwner(scope: context.scope, generations: context.generations, subject: .signed(signed.id)),
                scope: context.scope, generations: context.generations, deadline: input.deadline)
            guard case .artifactOwnership(let record)? = file?.record else { throw CocoaError(.fileReadUnknown) }
            bytes = try await Self.read(record.file, signing: signing)
        } catch {
            signing.remove()
            throw error
        }
    }

    static func read(_ file: ProtectedFileReference, signing: SigningTransactionFixture) async throws -> Data {
        let opened = try await signing.files.files(.read(file, leaseDeadline: signing.stage.deadline),
            authorization: signing.access)
        guard case .readLease(let lease) = opened.outcome else { throw CocoaError(.fileReadUnknown) }
        let reader = IpaByteCapture()
        try await signing.files.withBorrowedFile(lease, authorization: signing.access) { bytes in
            reader.set(Data(bytes))
        }
        return try XCTUnwrap(reader.data())
    }

    func workflow(_ io: IpaWriterFixture, clock: (any MonotonicClock)? = nil) -> IpaRepackagingAndExport {
        IpaRepackagingAndExport(clock: clock ?? signing.clock, current: { _ in try await io.context() },
            openWriter: { _, _, policy in try await io.open(policy) },
            handoff: { try await io.export($0, policy: $1, effect: $2) })
    }

    func prepare(_ io: IpaWriterFixture, preferIPA: Bool, export: Bool,
                 width: IpaRepackagingAndExport.ZIPWidth = .zip32,
                 workflow: IpaRepackagingAndExport? = nil) async throws -> IpaRepackagingAndExport.Prepared {
        let config = try await configuration(preferIPA: preferIPA, export: export)
        return try await (workflow ?? self.workflow(io)).prepare(signed, input: input, plan: signing.plan,
            configuration: config, width: width,
            archive: ArchivePolicy(), verification: VerificationPolicy(revision: report.policyRevision))
    }

    func configuration(preferIPA: Bool, export: Bool) async throws -> M08FrozenJobConfiguration {
        let context = signing.plan.context
        let scope = try Scope(installationID: context.scope.installationID)
        let global = try SettingScope(identity: scope)
        let settings = try [("SET-051", preferIPA), ("SET-052", export)].map {
            ConfigurationSetting(identity: .init(id: try SettingID($0.0), scope: global),
                                 value: SettingValue(boolean: $0.1), businessOwner: .artifacts)
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: scope, schemaVersion: 1, revision: context.configurationRevision),
                                          scope: global, settings: settings)
        let config = try await M08Settings.loadGlobalConfiguration(from: IpaSettings(snapshot),
            expectedScope: global, expectedRevision: context.configurationRevision)
        return .init(configuration: config)
    }

    func assertOriginalUnchanged() async throws {
        let original = try await signing.readOriginal()
        XCTAssertEqual(original, signing.originalBytes)
    }
}

private actor IpaWriterFixture {
    enum Fault { case close, diskFull, zip64, zip32EntryLimit, wrongReadback, staleAfterPromotion, staleBeforeOpen, cancelAfterClose, partialHandoff }
    let fixture: IpaFixture
    let fault: Fault?
    var calls: [String] = []
    private var writer: ArchiveStageWriter?
    private var promoted: ProtectedFileReference?

    init(_ fixture: IpaFixture, fault: Fault? = nil) {
        self.fixture = fixture
        self.fault = fault
    }

    func context() throws -> FrozenContext {
        let current = fixture.signing.plan.context
        guard fault == .staleBeforeOpen || fault == .staleAfterPromotion && promoted != nil else { return current }
        return try FrozenContext(operationID: current.operationID, scope: current.scope,
            configurationRevision: .init(rawValue: current.configurationRevision.rawValue + 1),
            generations: current.generations, deadline: current.deadline, interactionPolicy: current.interactionPolicy,
            planDigests: current.planDigests)
    }

    func open(_ policy: ArchivePolicy) throws -> IpaRepackagingAndExport.Writer {
        calls.append("open")
        let closeFault = fault == .close
        let writer = try ArchiveStageWriter(parentURL: fixture.signing.stageParent, id: UUID(),
            requiredBytes: fault == .diskFull ? .max : fixture.input.artifact.byteCount) { point, _ in
                if case .afterFileClose = point { return closeFault }
                return false
            }
        self.writer = writer
        do { try writer.protect() }
        catch { try writer.discard(); throw error }
        return .init(close: { try await self.close() },
                     reopenAndVerify: { try await self.reopen($0, policy: policy) },
                     promote: { try await self.promote($0) },
                     discard: { await self.discard() })
    }

    func close() throws -> ArtifactLease {
        calls.append("close")
        let writer = try XCTUnwrap(writer)
        try writer.file("input", executable: false) { descriptor in
            try ArchiveStageWriter.writeAll(fixture.bytes, to: descriptor, checkpoint: {})
        }
        try writer.seal(checkpoint: {})
        if fault == .cancelAfterClose { withUnsafeCurrentTask { $0?.cancel() } }
        let source = fixture.signed.artifact
        let artifact = try ArtifactRef(id: .init(digest: source.id.digest, kind: .init("export-ipa")),
            byteCount: source.byteCount, manifestID: source.manifestID, storageReferenceID: UUID())
        return try ArtifactLease(id: UUID(), artifact: artifact, operation: fixture.input.operation,
            scope: fixture.input.scope, generations: fixture.input.generations, deadline: fixture.input.deadline,
            issuedAt: fixture.signing.clock.now())
    }

    func reopen(_ candidate: ArtifactLease, policy: ArchivePolicy) throws -> IpaRepackagingAndExport.Readback {
        calls.append("reopen")
        let writer = try XCTUnwrap(writer)
        try writer.verifyRoot()
        let url = writer.url.appendingPathComponent("input")
        let data = try Data(contentsOf: url)
        guard data == fixture.bytes,
              Data(SHA256.hash(data: data)) == candidate.artifact.id.digest.digest.bytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let members = try data.withUnsafeBytes { try ZIPArchivePreflight(bytes: $0, policy: policy, checkpoint: {}).scan() }
        let archive = try Archive(url: url, accessMode: .read)
        var decodedCount = 0
        for entry in archive {
            let crc = try archive.extract(entry) { _ in }
            XCTAssertEqual(crc, entry.checksum)
            decodedCount += 1
        }
        XCTAssertEqual(decodedCount, members.count)
        let report = try VerificationReport(artifact: fault == .wrongReadback ? fixture.signed.artifact : candidate.artifact,
            policy: VerificationPolicy(revision: fixture.report.policyRevision), findings: fixture.report.findings)
        return .init(report: report, entryCount: fault == .zip32EntryLimit ? UInt64(UInt16.max) : UInt64(members.count),
            usesZIP64: fault == .zip64)
    }

    func promote(_ candidate: ArtifactLease) async throws -> ArtifactLease {
        calls.append("promote")
        let writer = try XCTUnwrap(writer)
        let signing = fixture.signing
        signing.sources.register(candidate.artifact, authorization: signing.access, writer: writer)
        defer { signing.sources.release(candidate.artifact) }
        let request = try ProtectedFileStage(id: candidate.artifact.storageReferenceID, source: .artifact(candidate.artifact),
            operation: candidate.operation, scope: candidate.scope, generations: candidate.generations,
            digest: candidate.artifact.id.digest.digest, byteCount: candidate.artifact.byteCount, deadline: candidate.deadline)
        let staged = try await signing.files.files(.stage(request), authorization: signing.access)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let committed = try await signing.files.files(.promote(file, expectedRevision: file.revision), authorization: signing.access)
        guard case .promoted(let retained) = committed.outcome else { throw CocoaError(.fileWriteUnknown) }
        promoted = retained
        try writer.discard()
        self.writer = nil
        return candidate
    }

    func export(_ input: ArtifactLease, policy: ArtifactExportPolicy, effect: EffectID) async throws -> EffectReceipt {
        calls.append("export")
        XCTAssertEqual(policy.recipientID, fixture.recipient)
        XCTAssertEqual(policy.destination, .documentPicker)
        let file = try XCTUnwrap(promoted)
        XCTAssertEqual(file.id, input.artifact.storageReferenceID)
        let data = try await IpaFixture.read(file, signing: fixture.signing)
        XCTAssertEqual(data, fixture.bytes)
        return EffectReceipt(operationID: input.operation.operationID, effectID: effect, scope: input.scope,
            generations: input.generations, subjectIDs: [.artifact(input.artifact.id)], recordedAt: Date(timeIntervalSince1970: 100),
            certainty: fault == .partialHandoff ? .partial : .confirmed, evidence: .init(level: .independentlyObserved, actualDigest: input.artifact.id.digest.digest))
    }

    func discard() {
        calls.append("discard")
        do { try writer?.discard(); writer = nil }
        catch { XCTFail("Fixture cleanup failed: private-ipa-sentinel") }
    }
}

private final class IpaByteCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    func set(_ value: Data) { lock.withLock { bytes = value } }
    func data() -> Data? { lock.withLock { bytes } }
}

private struct IpaSettings: ConfigurationPort {
    let stored: ConfigSnapshot
    init(_ stored: ConfigSnapshot) { self.stored = stored }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { stored }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}

private struct IpaDeadlineClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}
#endif
