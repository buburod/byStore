#if canImport(ByStoreM04Engine)
import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTANI0006Tests: XCTestCase {
    func testApprovedProtectedImportUsesNativeABIAndM17Readback() async throws {
        try await withLab { lab in
            let approval = try lab.approval()
            let adapter = lab.adapter(approval)
            let result = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                capability: lab.fixture.capability, approval: approval)
            XCTAssertEqual(result.result, 42)
            XCTAssertEqual(result.commit.disposition, .committed)
            let row = try await lab.read()
            XCTAssertEqual(row?.stateID, approval.stateID)
            XCTAssertEqual(row?.revision.rawValue, 1)
            XCTAssertEqual(row?.provisioningStatus, .unprovisioned)
            XCTAssertNil(row?.usableADIReference)
            XCTAssertNotNil(row?.libraryManifestDigest)
            XCTAssertFalse(String(reflecting: result).contains(lab.fixture.scope.providerID.rawValue))
            await expect(.staleGeneration) {
                _ = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            let unchanged = try await lab.read()
            XCTAssertEqual(unchanged, row)
        }
    }

    func testAuthorizedRemoteODAUsesSeparateSignedStagedInputAndFreshMemory() async throws {
        for token: UInt64 in [20, 30] {
            try await withLab(origin: .remoteODA(approvedChannel: "https://private-lab.example.invalid/release")) { lab in
                let approval = try lab.approval(token: token)
                let result = try await lab.adapter(approval).execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
                XCTAssertEqual(result.result, token + 22)
                let state = try await lab.read()
                XCTAssertEqual(state?.scope, approval.request.scope)
                XCTAssertNil(state?.usableADIReference)
            }
        }
    }

    func testWrongEngineModeAndABICannotCommit() async throws {
        try await withLab { lab in
            let wrongBuild = try lab.approval(engineHash: String(repeating: "1", count: 64))
            await expect(.userRejected) {
                _ = try await lab.adapter(wrongBuild).execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: wrongBuild)
            }
            let wrongABI = try lab.approval(abi: 2)
            await expect(.userRejected) {
                _ = try await lab.adapter(wrongABI).execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: wrongABI)
            }
            let wrongMode = try lab.approval(origin: .remoteODA(approvedChannel: "https://private-lab.example.invalid"))
            await expect(.staleGeneration) {
                _ = try await lab.adapter(wrongMode).execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: wrongMode)
            }
            let absent = try await lab.read()
            XCTAssertNil(absent)
        }
    }

    func testInstructionBudgetExhaustionLeavesNoWriteAndNextContextStartsFresh() async throws {
        try await withLab { lab in
            let approval = try lab.approval()
            let adapter = lab.adapter(approval)
            await expect(.unavailable) {
                _ = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval, instructionLimit: 12)
            }
            let absent = try await lab.read()
            XCTAssertNil(absent)
            let result = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                capability: lab.fixture.capability, approval: approval)
            XCTAssertEqual(result.result, 42)
        }
    }

    func testStaleOwnerAfterNativeReturnPreservesLastGood() async throws {
        try await withLab { lab in
            let initial = try await lab.seed()
            let approval = try lab.approval(expected: initial.revision, stateID: initial.stateID)
            let changed = try lab.approval(expected: .init(rawValue: initial.revision.rawValue + 1), stateID: initial.stateID)
            let witness = LabApprovalReadback(approval: approval, changed: changed, after: 2)
            let adapter = lab.adapter(approval, current: { _ in await witness.read() })
            await expect(.staleGeneration) {
                _ = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            let count = await witness.reads
            XCTAssertEqual(count, 3)
            let retained = try await lab.read()
            XCTAssertEqual(retained, initial)
        }
    }

    func testCancellationAndRevocationPreventNewNativeWork() async throws {
        try await withLab { lab in
            let approval = try lab.approval()
            let state = LabApprovalGate()
            let adapter = lab.adapter(approval, current: { _ in
                await state.enter()
                return approval
            })
            let task = Task {
                try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            await state.awaitEntry()
            task.cancel()
            await state.release()
            await expect(.cancelled) { _ = try await task.value }
            let absent = try await lab.read()
            XCTAssertNil(absent)

            let revocation = LabApprovalGate()
            let another = lab.adapter(approval, current: { _ in
                await revocation.enter()
                return approval
            })
            let revoked = Task {
                try await another.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            await revocation.awaitEntry()
            await another.revoke(lab.fixture.scope)
            await revocation.release()
            await expect(.staleGeneration) { _ = try await revoked.value }
            let stillAbsent = try await lab.read()
            XCTAssertNil(stillAbsent)
        }
    }

    func testUnknownM17CommitIsReconciledWithoutRunningAgain() async throws {
        try await withLab(fault: .unknownAfterSave) { lab in
            let approval = try lab.approval()
            let adapter = lab.adapter(approval)
            await expect(.unknownOutcome) {
                _ = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            await expect(.unavailable) {
                _ = try await adapter.execute(lab.candidate, from: lab.fixture.lease(lab.file),
                    capability: lab.fixture.capability, approval: approval)
            }
            let readback = try await adapter.reconcile(approval.request)
            XCTAssertEqual(readback?.result, 42)
            XCTAssertEqual(readback?.commit.disposition, .committed)
            let retained = try await lab.read()
            XCTAssertEqual(retained?.revision.rawValue, 1)
            XCTAssertNil(retained?.usableADIReference)
        }
    }

    private func withLab(origin: ADICandidateStaging.Origin = .protectedImport(approvedOrigin: "private-lab-origin"),
                         fault: PrivateStoreFault = .none, body: (LabFixture) async throws -> Void) async throws {
        guard let location = ProcessInfo.processInfo.environment["BYSTORE_ADI_LAB_ROOT"] else {
            throw XCTSkip("This qualification uses the externally retained approved Phase 2D fixture root.")
        }
        let lab = try await LabFixture.open(approved: URL(fileURLWithPath: location), origin: origin, fault: fault)
        do {
            try await body(lab)
            try await lab.store.close()
        } catch {
            try? await lab.store.close()
            throw error
        }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected typed rejection.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: problem).contains("private-lab"))
            if code == .unknownOutcome { XCTAssertEqual(problem.recoveryAction, .reconcileEffect) }
        } catch {
            XCTFail("Expected a typed Failure.", file: file, line: line)
        }
    }
}

private struct LabFixture: Sendable {
    let fixture: ADIStageFixture
    let staging: ADICandidateStaging
    let file: ProtectedFileReference
    let candidate: ADICandidateStaging.Candidate
    let store: PrivateStore
    let repository: AnisetteRepository

    static func open(approved: URL, origin: ADICandidateStaging.Origin, fault: PrivateStoreFault) async throws -> Self {
        let paper = try Data(contentsOf: approved.appendingPathComponent("paper.so"))
        let pencil = try Data(contentsOf: approved.appendingPathComponent("pencil.so"))
        let f = try ADIStageFixture(origin: origin, payloads: [.init("paper.so", paper), .init("pencil.so", pencil)])
        let file = try await f.protectedPackage()
        let permit: ADICandidateStaging.Permit
        let evidence: ADICandidateStaging.Evidence
        switch origin {
        case .protectedImport:
            permit = try f.permit()
            evidence = .pinnedManifest(f.encoded)
        case .remoteODA:
            let signer = Curve25519.Signing.PrivateKey()
            permit = try f.permit(trust: .authenticatedReleaseKey(signer.publicKey.rawRepresentation))
            evidence = try .signedManifest(f.encoded, signature: signer.signature(for: f.encoded))
        }
        let staging = f.staging(permit)
        let candidate = try await staging.stage(evidence, from: f.lease(file), capability: f.capability, scope: f.scope)
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.providerResetWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: f.root.appendingPathComponent("provider-store"), installationID: f.scope.installationID,
                                 clock: f.clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw LabFixtureError.storageUnavailable }
        if fault != .none { await store.armFaultForTesting(fault) }
        let repo = AnisetteRepository(store: store, schema: schema, clock: f.clock, vault: NoLabSecrets(), files: f.files)
        return Self(fixture: f, staging: staging, file: file, candidate: candidate, store: store, repository: repo)
    }

    func approval(origin: ADICandidateStaging.Origin? = nil, engineHash: String = LocalAnisetteAdapter.approvedEngineHash,
                  abi: UInt32 = 1, token: UInt64 = 20, expected: ProviderStateRevision? = nil,
                  stateID: ProviderStateID = .init(UUID())) throws -> LocalAnisetteAdapter.Approval {
        let request = try AnisetteRequest(operation: file.operation, scope: fixture.scope, purpose: AnisettePurpose(rawValue: "synthetic-adi-qualification"),
                                          deadline: fixture.capability.deadline)
        return LocalAnisetteAdapter.Approval(request: request, origin: origin ?? candidate.manifest.origin,
            package: file, artifactDigest: try ByStoreDomain.SHA256Digest(hex: engineHash), abi: abi,
            stateID: stateID, expectedRevision: expected, token: token)
    }

    func adapter(_ approval: LocalAnisetteAdapter.Approval, current: LocalAnisetteAdapter.Current? = nil) -> LocalAnisetteAdapter {
        .init(staging: staging, repository: repository,
              current: current ?? { @Sendable _ in approval }, clock: fixture.clock)
    }

    func read() async throws -> ProviderStateSnapshot? {
        let result = try await repository.read(fixture.scope, operation: file.operation, deadline: fixture.capability.deadline)
        switch result {
        case .absent: return nil
        case .retained(let row): return row
        case .conflicting: throw LabFixtureError.storageUnavailable
        }
    }

    func seed() async throws -> ProviderStateSnapshot {
        let state = try ProviderStateSnapshot(stateID: .init(UUID()), scope: fixture.scope, revision: .init(rawValue: 1),
            provisioningStatus: .unprovisioned, adiIdentifierReference: nil, adiBlobReference: nil,
            libraryManifestDigest: nil, protectedGenerations: fixture.capability.generations)
        let prepared = try await repository.prepare(state, replacing: nil, operation: file.operation,
                                                    deadline: fixture.capability.deadline)
        let receipt = try await repository.submit(prepared)
        guard receipt.disposition == .committed else { throw LabFixtureError.storageUnavailable }
        return state
    }
}

private struct NoLabSecrets: ProviderVaultMetadataReading {
    func recoveryMetadataInventoryPage(partition: RecoveryPartition,
                                       registeredBindings: [RecoveryPhysicalResourceIdentity],
                                       afterAccount: String?, limit: Int) async throws -> ScopedVaultRecoveryMetadataPage {
        .init(entries: [], revision: 1, nextAccount: nil, scannedCount: 0, leaseEpoch: 0,
              protectionEpoch: 0, metadataEpoch: 0, issue: nil)
    }
}

private actor LabApprovalReadback {
    let approval: LocalAnisetteAdapter.Approval
    let changed: LocalAnisetteAdapter.Approval
    let after: Int
    private(set) var reads = 0

    init(approval: LocalAnisetteAdapter.Approval, changed: LocalAnisetteAdapter.Approval, after: Int) {
        self.approval = approval
        self.changed = changed
        self.after = after
    }

    func read() -> LocalAnisetteAdapter.Approval {
        reads += 1
        return reads > after ? changed : approval
    }
}

private actor LabApprovalGate {
    private var arrived = false
    private var ready: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?

    func enter() async {
        arrived = true
        ready?.resume()
        ready = nil
        await withCheckedContinuation { blocked = $0 }
    }

    func awaitEntry() async {
        if arrived { return }
        await withCheckedContinuation { ready = $0 }
    }

    func release() {
        blocked?.resume()
        blocked = nil
    }
}

private enum LabFixtureError: Error { case storageUnavailable }
#endif
