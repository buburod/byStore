import ByStoreDomain
import ByStoreWorkflows
import struct CryptoKit.SHA256
import XCTest

final class BSTDEV0026Tests: XCTestCase {
    func testIPAWritesBoundedRangesAndRecordsOnlyTheVerifiedStage() async throws {
        let f = try await UploadFixture()
        let outcome = try await f.upload()
        guard case .staged(let transfer, let proof) = outcome,
              case .effect(let receipt) = proof.result else { return XCTFail("Expected verified staging") }
        XCTAssertEqual(transfer.source, f.source)
        XCTAssertEqual(transfer.command.requiredCapability, .artifactTransfer)
        XCTAssertTrue(transfer.stagingName.value.hasSuffix(".ipa"))
        XCTAssertTrue(transfer.stagingName.value.contains(f.context.operation.attemptID.rawValue.uuidString))
        XCTAssertEqual(receipt.subjectIDs, f.effect.subjectIDs)
        XCTAssertEqual(receipt.serviceGeneration, f.deviceLease.serviceGeneration)
        XCTAssertEqual(receipt.evidence.actualDigest, f.source.lease.artifact.id.digest.digest)
        XCTAssertEqual(proof.evidence, .readBackVerified)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit", "open", "read", "write", "read", "write", "readback", "drain", "observe"])
        XCTAssertEqual(state.chunks, [1_048_576, 17])
        XCTAssertEqual(state.journal.effects.map(\.intent.kind), [.artifactWrite])
        XCTAssertEqual(state.journal.effects.map(\.status), [.observed])
        XCTAssertEqual(state.journal.phase, .transferring)
        XCTAssertNil(state.journal.completion)
        XCTAssertFalse(String(reflecting: outcome).contains(transfer.stagingName.value))
    }

    func testDirectoryUploadWithIPAPreferenceDisabledUsesExactSortedFilesAndEmptyEntries() async throws {
        let f = try await UploadFixture(directory: true, preferIPA: false)
        let outcome = try await f.upload(ipa: .init(lease: f.source.lease, layout: .ipa))
        guard case .staged(let transfer, _) = outcome,
              case .applicationBundle(let entries) = transfer.source.layout else { return XCTFail("Expected directory staging") }
        XCTAssertTrue(transfer.stagingName.value.hasSuffix(".app"))
        XCTAssertEqual(entries.map(\.path.value), ["Empty", "Resources", "Resources/EmptyFile", "Resources/private-afc-artifact"])
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit", "open", "create", "create", "create", "create", "read", "write", "readback", "drain", "observe"])
        XCTAssertEqual(state.chunks, [31])
        XCTAssertFalse(String(reflecting: outcome).contains("private-afc-artifact"))
    }

    func testFullResignWithMissingPreparedIPAPreservesDirectoryFallback() async throws {
        let f = try await UploadFixture(directory: true, kind: .fullResign)
        guard case .staged(let transfer, _) = try await f.upload() else { return XCTFail("Expected the retained directory") }
        XCTAssertTrue(transfer.stagingName.value.hasSuffix(".app"))
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.journal.plan.kind, .fullResign)
        XCTAssertEqual(state.journal.effects.map(\.intent.kind), [.artifactWrite])
    }

    func testDirectoryReadbackOrderDoesNotChangeTheExactStage() async throws {
        let f = try await UploadFixture(directory: true, fault: .reverseDirectoryReadback)
        guard case .staged(_, let proof) = try await f.upload() else {
            return XCTFail("Expected equivalent directory readback to verify")
        }
        XCTAssertEqual(proof.evidence, .readBackVerified)
    }

    func testShortWritePreservesExactProgressAndNeverProducesAnInstallSubmission() async throws {
        let f = try await UploadFixture(fault: .shortWrite)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .partialEffect, bytes: 1_048_575)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit", "open", "read", "write", "drain"])
        XCTAssertEqual(state.journal.effects.first?.intent.kind, .artifactWrite)
        XCTAssertEqual(state.journal.effects.first?.status, .submitted)
    }

    func testDisconnectDuringFirstWriteAndCleanupFailurePreserveTheOriginalAttempt() async throws {
        let f = try await UploadFixture(fault: .disconnectAndCleanupFailure)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .transportFailure, bytes: 0, cleanupCode: .backendFailure)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit", "open", "read", "write", "drain"])
        XCTAssertTrue(state.journal.hasUnresolvedEffects)
    }

    func testSourceStorageFailureStopsTheUploadAndPreservesTheTransferIntent() async throws {
        let f = try await UploadFixture(fault: .sourceUnavailable)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .persistenceFailure, bytes: 0)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit", "open", "read", "drain"])
        XCTAssertTrue(state.journal.hasUnresolvedEffects)
    }

    func testARejectedJournalClaimPreventsOpeningTheStage() async throws {
        let f = try await UploadFixture(fault: .rejectSubmission)
        await expect(.persistenceFailure) { _ = try await f.upload() }
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps, ["submit"])
        XCTAssertEqual(state.journal.revision, f.journal.revision)
        XCTAssertEqual(state.journal.effects.first?.status, .intended)
    }

    func testVerifiedReadbackSurvivesACommitFailureForOriginalReconciliation() async throws {
        let f = try await UploadFixture(fault: .rejectObservation)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .persistenceFailure, bytes: f.source.lease.artifact.byteCount, verified: true)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps.suffix(3), ["readback", "drain", "observe"])
        XCTAssertEqual(state.journal.effects.first?.status, .submitted)
    }

    func testAWriteAcknowledgementCannotStandInForIndependentReadback() async throws {
        for fault in [UploadFault.transportAcknowledgement, .wrongLength, .wrongDigest, .wrongLayout, .wrongStage, .wrongService] {
            let f = try await UploadFixture(fault: fault)
            let outcome = try await f.upload()
            let code: FailureCode = fault == .wrongStage || fault == .wrongService ? .staleGeneration : .integrityFailure
            f.assertRecovery(outcome, code: code, bytes: f.source.lease.artifact.byteCount)
            let state = await f.owner.snapshot()
            XCTAssertEqual(state.steps.suffix(2), ["readback", "drain"])
            XCTAssertEqual(state.journal.effects.first?.status, .submitted)
        }
    }

    func testDrainFailureAfterIndependentReadbackPreservesEvidenceAndCleanupClassification() async throws {
        let f = try await UploadFixture(fault: .rejectDrainAfterReadback)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .backendFailure, bytes: f.source.lease.artifact.byteCount, verified: true)
        guard case .reconciliationRequired(_, _, _, let primary, _) = outcome else {
            return XCTFail("Expected original transfer reconciliation")
        }
        XCTAssertEqual(primary.phase, .cleaning)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps.suffix(2), ["readback", "drain"])
        XCTAssertTrue(state.journal.hasUnresolvedEffects)
    }

    func testGenerationChangeDuringReadbackCannotPublishAStage() async throws {
        let f = try await UploadFixture(fault: .changeGenerationDuringReadback)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .staleGeneration, bytes: f.source.lease.artifact.byteCount)
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps.suffix(2), ["readback", "drain"])
        XCTAssertEqual(state.journal.effects.first?.status, .submitted)
    }

    func testCorruptedLocalStreamNeverReachesReadbackOrVerification() async throws {
        let f = try await UploadFixture(fault: .alterSourceData)
        let outcome = try await f.upload()
        f.assertRecovery(outcome, code: .integrityFailure, bytes: f.source.lease.artifact.byteCount)
        let state = await f.owner.snapshot()
        XCTAssertFalse(state.steps.contains("readback"))
        XCTAssertEqual(state.journal.effects.first?.status, .submitted)
    }

    func testMalformedTreesAndOversizedArtifactsFailBeforeJournalOrTransport() async throws {
        let folder = try DeviceRelativePath("missing")
        let child = try DeviceRelativePath("Other/value")
        let f = try await UploadFixture(directory: true, preferIPA: false)
        guard case .applicationBundle(let entries) = f.source.layout else { return XCTFail("Expected fixture directory") }
        for invalid in [entries + [.directory(folder), .directory(folder)],
                        [.file(child, byteCount: f.source.lease.artifact.byteCount, digest: f.source.lease.artifact.id.digest.digest)],
                        entries + [.directory(try DeviceRelativePath("resources"))],
                        [.file(try DeviceRelativePath("file"), byteCount: UInt64.max, digest: f.source.lease.artifact.id.digest.digest)]] {
            let source = AfcArtifactUpload.Source(lease: f.source.lease, layout: .applicationBundle(invalid))
            await expect(.invalidInput) { _ = try await f.upload(bundle: source) }
        }
        let oversized = try await UploadFixture(overrideSize: ArchivePolicy.maximumCompressedInputBytes + 1)
        await expect(.invalidInput) { _ = try await oversized.upload() }
        let states = await (f.owner.snapshot(), oversized.owner.snapshot())
        XCTAssertTrue(states.0.steps.isEmpty && states.1.steps.isEmpty)
    }

    func testWrongScopeWrongCapabilityAndNormalRenewalHaveNoUploadAuthority() async throws {
        let f = try await UploadFixture()
        let foreign = try await UploadFixture(installationNumber: 75)
        await expect(.staleGeneration) { _ = try await f.upload(ipa: foreign.source) }
        await expect(.staleGeneration) { _ = try await f.upload(configuration: foreign.configuration) }
        let wrongCapability = try await UploadFixture(capability: .ipaInstall)
        await expect(.staleGeneration) { _ = try await wrongCapability.upload() }
        let renewal = try await UploadFixture(kind: .profileRefresh)
        await expect(.invalidInput) { _ = try await renewal.upload() }
        let states = await (f.owner.snapshot(), wrongCapability.owner.snapshot(), renewal.owner.snapshot())
        XCTAssertTrue(states.0.steps.isEmpty && states.1.steps.isEmpty && states.2.steps.isEmpty)
    }

    func testCancellationAndExpiryDuringSourceReadPreventAWriteAndDrainTheStage() async throws {
        for expires in [false, true] {
            let gate = UploadGate()
            let f = try await UploadFixture(gate: gate)
            let task = Task { try await f.upload() }
            await gate.waitUntilParked()
            if expires { f.clock.expire() } else { task.cancel() }
            await gate.release()
            let outcome = try await task.value
            f.assertRecovery(outcome, code: expires ? .deadlineExceeded : .cancelled, bytes: 0)
            let state = await f.owner.snapshot()
            XCTAssertEqual(state.steps, ["submit", "open", "read", "drain"])
        }
    }

    func testAConcurrentOrRepeatedClaimCannotOpenTheSameStageTwice() async throws {
        let gate = UploadGate()
        let f = try await UploadFixture(gate: gate)
        let first = Task { try await f.upload() }
        await gate.waitUntilParked()
        if let duplicate = try? await f.upload() {
            f.assertRecovery(duplicate, code: .staleGeneration, bytes: 0)
        } else {
            XCTFail("The outstanding claim must retain original reconciliation")
        }
        await gate.release()
        guard case .staged = try await first.value else { return XCTFail("Expected the original claimant to finish") }
        await expect(.staleGeneration) { _ = try await f.upload() }
        let state = await f.owner.snapshot()
        XCTAssertEqual(state.steps.filter { $0 == "open" }.count, 1)
        XCTAssertEqual(state.steps.filter { $0 == "drain" }.count, 1)
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected \(code)") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(String(reflecting: failure).contains("private-afc"))
        } catch { XCTFail("Expected a typed failure") }
    }
}

private enum UploadFault: Equatable, Sendable {
    case none, shortWrite, disconnectAndCleanupFailure, sourceUnavailable, rejectSubmission, rejectObservation
    case transportAcknowledgement, wrongLength, wrongDigest, wrongLayout, wrongStage, wrongService
    case changeGenerationDuringReadback, alterSourceData, rejectDrainAfterReadback, reverseDirectoryReadback
}

private struct UploadFixture: Sendable {
    let clock = UploadClock()
    let context: DeviceRequestContext
    let configuration: M08FrozenJobConfiguration
    let source: AfcArtifactUpload.Source
    let effect: EffectIntent
    let deviceLease: DeviceLease
    let journal: OperationSnapshot
    let owner: UploadOwner
    let directory: Bool

    init(directory: Bool = false, preferIPA: Bool = true, installationNumber: UInt8 = 2,
         overrideSize: UInt64? = nil, capability: DeviceCapability = .artifactTransfer, kind: OperationKind = .install,
         fault: UploadFault = .none, gate: UploadGate? = nil) async throws {
        self.directory = directory
        let now = clock.now()
        let installation = InstallationID(rawValue: Self.id(installationNumber))
        let device = DeviceID(rawValue: Self.id(3))
        let revision = ConfigurationRevision(rawValue: 4)
        let global = try SettingScope(identity: Scope(installationID: installation))
        let configID = ConfigSnapshotID(scope: global.identity, schemaVersion: SettingSchema.v1Version, revision: revision)
        let setting = ConfigurationSetting(identity: .init(id: try SettingID("SET-051"), scope: global),
                                           value: .init(boolean: preferIPA), businessOwner: .artifacts)
        let config = UploadConfiguration(snapshot: try ConfigSnapshot(id: configID, scope: global, settings: [setting]))
        configuration = try await M08FrozenJobConfiguration(configuration: M08Settings.loadGlobalConfiguration(
            from: config, expectedScope: global, expectedRevision: revision))

        let scope = try Scope(installationID: installation, deviceID: device)
        let operation = OperationIdentity(operationID: .init(rawValue: Self.id(5)), attemptID: .init(rawValue: Self.id(6)),
                                          parentOperationID: .init(rawValue: Self.id(21)), requestID: .init(rawValue: Self.id(7)))
        let generations = ContextGenerations(device: .init(rawValue: 8), pairing: .init(rawValue: 9))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 500))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: deadline)
        self.context = context

        let bytes = Data(repeating: 49, count: directory ? 31 : 1_048_593)
        let digest = try Self.digest(bytes)
        let artifactID = ArtifactID(digest: .init(digest: digest), kind: ArtifactKindID(directory ? "fixture-bundle" : "fixture-ipa"))
        let artifact = try ArtifactRef(id: artifactID, byteCount: overrideSize ?? UInt64(bytes.count),
                                       manifestID: directory ? .init(digest: digest) : nil, storageReferenceID: Self.id(11))
        let lease = try ArtifactLease(id: Self.id(12), artifact: artifact, operation: operation, scope: scope,
                                      generations: generations, deadline: deadline, issuedAt: now)
        let layout: AfcArtifactUpload.Layout = directory ? .applicationBundle([
            .file(try DeviceRelativePath("Resources/private-afc-artifact"), byteCount: 31, digest: digest),
            .directory(try DeviceRelativePath("Resources")), .directory(try DeviceRelativePath("Empty")),
            .file(try DeviceRelativePath("Resources/EmptyFile"), byteCount: 0, digest: try Self.digest(Data())),
        ]) : .ipa
        source = .init(lease: lease, layout: layout)
        let key = try CapabilityKey(backend: .init(identifier: "fixture-idevice", revision: "fixture"),
                                    artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone",
                                    protocolKind: .lockdown, route: .localNetwork, service: .init("fixture-private-afc"),
                                    featureVariant: "fixture")
        let capabilityRequest = try CapabilityRequest(target: device, capability: capability, key: key, context: context)
        let qualified = try CapabilitySnapshot(target: device, capability: capability, key: key, status: .qualified(.init(rawValue: Self.id(14))),
                                               generations: generations, observedAt: now, expiresAt: deadline.instant)
        deviceLease = try DeviceLease(id: Self.id(13), request: capabilityRequest, capability: qualified,
                                     serviceGeneration: .init(serviceID: key.service, generation: .init(rawValue: 15)),
                                     expiresAt: deadline.instant, now: now)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: revision,
                                       generations: generations, deadline: .init(instant: Date(timeIntervalSince1970: 1_800_000_000)),
                                       interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: kind, context: frozen, requestID: .init(rawValue: Self.id(7)),
                                     parentOperationID: operation.parentOperationID, version: .init(revision: 1, digest: digest),
                                     deadline: deadline)
        let effect = OperationEffectIntent(operationID: operation.operationID, effectID: .init(rawValue: Self.id(16)),
                                           attemptID: operation.attemptID, planVersion: plan.version, kind: .artifactWrite,
                                           scope: scope, generations: generations, subjectIDs: [.device(device), .artifact(artifactID)],
                                           desiredDigest: digest, deadline: deadline, requiresObservation: true)
        self.effect = effect
        let journal = try OperationSnapshot(restoring: plan, attemptID: operation.attemptID, revision: .init(rawValue: 3),
            state: .running, phase: .transferring, progress: .init(completedUnits: 0, totalUnits: nil, sequence: .init(rawValue: 0)),
            effects: [.init(intent: effect)], cancellationRequested: false, failure: nil, completion: nil, waitingPrerequisite: nil,
            recoveryReason: nil, executionMode: .normal, retryOf: nil)
        self.journal = journal
        owner = UploadOwner(journal: journal, source: source, deviceLease: deviceLease, bytes: bytes, fault: fault, gate: gate)
    }

    func upload(ipa: AfcArtifactUpload.Source? = nil, bundle: AfcArtifactUpload.Source? = nil,
                configuration: M08FrozenJobConfiguration? = nil) async throws -> AfcArtifactUpload.Outcome {
        let workflow = AfcArtifactUpload(clock: clock, read: { try await owner.read($0, $1, $2, $3) },
                                         validateAuthority: { try await owner.validate($0) },
                                         transport: owner, apply: { try await owner.apply($0) })
        return try await workflow.upload(ipa: ipa ?? (directory ? nil : source), bundle: bundle ?? (directory ? source : nil),
                                         configuration: configuration ?? self.configuration, context: context,
                                         deviceLease: deviceLease, effect: effect, journal: journal)
    }

    func assertRecovery(_ outcome: AfcArtifactUpload.Outcome, code: FailureCode, bytes: UInt64,
                        cleanupCode: FailureCode? = nil, verified: Bool = false) {
        guard case .reconciliationRequired(let transfer, let received, let readback, let primary, let cleanup) = outcome else {
            return XCTFail("Expected original transfer reconciliation")
        }
        XCTAssertEqual(transfer.context, context)
        XCTAssertEqual(transfer.effect, effect)
        XCTAssertEqual(received, bytes)
        XCTAssertEqual(primary.code, code)
        XCTAssertEqual(cleanup?.code, cleanupCode)
        XCTAssertEqual(readback != nil, verified)
        for value in [String(reflecting: outcome), String(reflecting: primary), String(describing: primary)] {
            XCTAssertFalse(value.contains("private-afc"))
            XCTAssertFalse(value.contains(transfer.stagingName.value))
        }
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 26, value))
    }

    static func digest(_ data: Data) throws -> SHA256Digest { try SHA256Digest(bytes: Data(SHA256.hash(data: data))) }
}

private actor UploadOwner: AfcUploadTransport {
    private var journal: OperationSnapshot
    private let source: AfcArtifactUpload.Source
    private let deviceLease: DeviceLease
    private let bytes: Data
    private let fault: UploadFault
    private let gate: UploadGate?
    private var stale = false
    private var steps: [String] = []
    private var chunks: [Int] = []
    private var paths: [DeviceRelativePath: Data] = [:]
    private var directories: Set<DeviceRelativePath> = []
    private var stagedIPA = Data()

    init(journal: OperationSnapshot, source: AfcArtifactUpload.Source, deviceLease: DeviceLease,
         bytes: Data, fault: UploadFault, gate: UploadGate?) {
        self.journal = journal
        self.source = source
        self.deviceLease = deviceLease
        self.bytes = bytes
        self.fault = fault
        self.gate = gate
    }

    func snapshot() -> (steps: [String], chunks: [Int], journal: OperationSnapshot) { (steps, chunks, journal) }

    func validate(_ transfer: AfcArtifactUpload.Transfer) throws {
        guard !stale, transfer.source.lease == source.lease, transfer.deviceLease == deviceLease else {
            throw failure(.staleGeneration)
        }
    }

    func apply(_ event: OperationEvent) throws -> OperationSnapshot {
        switch event.payload {
        case .effectSubmitted:
            steps.append("submit")
            if fault == .rejectSubmission { throw NSError(domain: "private-afc-journal", code: 80) }
        case .effectObserved:
            steps.append("observe")
            if fault == .rejectObservation { throw NSError(domain: "private-afc-journal", code: 81) }
        default: throw failure(.invalidInput)
        }
        journal = try OperationReducer().reduce(journal, event)
        return journal
    }

    func read(_ lease: ArtifactLease, _ path: DeviceRelativePath?, _ offset: UInt64, _ maximum: Int) async throws -> Data {
        guard lease == source.lease else { throw failure(.staleGeneration) }
        steps.append("read")
        if steps.filter({ $0 == "read" }).count == 1 { await gate?.park() }
        if fault == .sourceUnavailable { throw NSError(domain: "private-afc-lease", code: 82) }
        if fault == .alterSourceData { return Data(repeating: 55, count: maximum) }
        return bytes.subdata(in: Int(offset)..<(Int(offset) + maximum))
    }

    func openStage(_ transfer: AfcArtifactUpload.Transfer) throws {
        try validate(transfer)
        steps.append("open")
    }

    func create(_ entry: AfcArtifactUpload.Entry, in transfer: AfcArtifactUpload.Transfer) throws {
        try validate(transfer)
        switch entry {
        case .directory(let path):
            guard directories.insert(path).inserted else { throw failure(.invalidInput) }
        case .file(let path, _, _):
            guard paths[path] == nil else { throw failure(.invalidInput) }
            paths[path] = Data()
        }
        steps.append("create")
    }

    func write(_ bytes: Data, path: DeviceRelativePath?, offset: UInt64, in transfer: AfcArtifactUpload.Transfer) throws -> UInt64 {
        try validate(transfer)
        steps.append("write")
        chunks.append(bytes.count)
        if fault == .shortWrite { return UInt64(bytes.count - 1) }
        if fault == .disconnectAndCleanupFailure { throw failure(.transportFailure) }
        if let path {
            guard let existing = paths[path], UInt64(existing.count) == offset else { throw failure(.invalidInput) }
            paths[path] = existing + bytes
        } else {
            guard UInt64(stagedIPA.count) == offset else { throw failure(.invalidInput) }
            stagedIPA.append(bytes)
        }
        return UInt64(bytes.count)
    }

    func finishAndReadBack(_ transfer: AfcArtifactUpload.Transfer) throws -> AfcArtifactUpload.Readback {
        try validate(transfer)
        steps.append("readback")
        let effect = transfer.effect
        let actual: SHA256Digest
        let count: UInt64
        let layout: AfcArtifactUpload.Layout
        switch transfer.source.layout {
        case .ipa:
            actual = try UploadFixture.digest(stagedIPA)
            count = UInt64(stagedIPA.count)
            layout = .ipa
        case .applicationBundle:
            let stagedFiles = try paths.sorted { $0.key.value < $1.key.value }
                .map { AfcArtifactUpload.Entry.file($0.key, byteCount: UInt64($0.value.count), digest: try UploadFixture.digest($0.value)) }
            let ordered = (stagedFiles + directories.map(AfcArtifactUpload.Entry.directory)).sorted { $0.path.value < $1.path.value }
            layout = .applicationBundle(fault == .reverseDirectoryReadback ? Array(ordered.reversed()) : ordered)
            // The fixture's sole nonempty file represents the M08 artifact's content digest.
            let contents = paths.values.first(where: { !$0.isEmpty }) ?? Data()
            actual = try UploadFixture.digest(contents)
            count = UInt64(contents.count)
        }
        let observation = Observation(id: .init(rawValue: UploadFixture.id(18)), operationID: effect.operationID,
            effectID: effect.effectID, scope: effect.scope, generations: effect.generations,
            serviceGeneration: fault == .wrongService ? nil : deviceLease.serviceGeneration,
            subjectIDs: effect.subjectIDs, observedAt: Date(timeIntervalSince1970: 1_780_000_000),
            evidence: .init(level: fault == .transportAcknowledgement ? .serviceAcknowledged : .independentlyObserved,
                            expectedDigest: effect.desiredDigest, actualDigest: fault == .wrongDigest ? nil : actual))
        if fault == .changeGenerationDuringReadback { stale = true }
        return .init(operation: transfer.context.operation,
                     stagingName: fault == .wrongStage ? try DeviceStagingName("private-afc-other") : transfer.stagingName,
                     byteCount: fault == .wrongLength ? count - 1 : count,
                     layout: fault == .wrongLayout ? .applicationBundle([]) : layout, observation: observation)
    }

    func drain(_ transfer: AfcArtifactUpload.Transfer) throws {
        guard transfer.deviceLease == deviceLease else { throw failure(.staleGeneration) }
        steps.append("drain")
        if fault == .disconnectAndCleanupFailure || fault == .rejectDrainAfterReadback {
            throw NSError(domain: "private-afc-cleanup", code: 83)
        }
    }

    private func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .transferring, retry: .never,
                                      effectCertainty: .unavailable, recoveryAction: .none),
                operationID: journal.operationID, attemptID: journal.attemptID, scope: journal.scope)
    }
}

private struct UploadConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard scope == snapshot.scope else { throw rejection }
        return snapshot
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw rejection }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw rejection }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw rejection }
    private var rejection: NSError { NSError(domain: "private-afc-configuration", code: 84) }
}

private final class UploadClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 500 } }
}

private actor UploadGate {
    private var hold: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { pending in
            hold = pending
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilParked() async {
        if hold != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        hold?.resume()
        hold = nil
    }
}
