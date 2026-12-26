import ByStoreDomain
import CryptoKit
import Foundation
import XCTest
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPRV0001Tests: XCTestCase {
    func testEmptyOwnerInventoryAtInitialRevisionCanAttest() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let request = try await fixture.query(store)
        XCTAssertEqual(request.query.view.revision.value, 0)
        let page = try await fixture.owner(store).inventory(request)
        XCTAssertTrue(page.entries.isEmpty)
        guard case .complete(let summary) = page.end else { return XCTFail("Expected complete empty inventory") }
        XCTAssertEqual(summary.query, request.query)
        XCTAssertEqual(summary.scannedCount, 0)
        XCTAssertGreaterThan(summary.inventoryRevision, 0)
        try await store.close()
    }

    func testExactDraftAndProfileCommitTogetherAndReopenAsHistorical() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let file = try await fixture.promote()
        let initial = try await fixture.revision(store)
        let plan = try fixture.plan()
        let profiles = try fixture.profiles(plan)
        let repository = fixture.owner(store)
        let receipt = try await repository.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: initial)
        XCTAssertEqual(receipt.disposition, .committed)
        XCTAssertEqual(receipt.resultingRevision, try initial.successor())
        try await store.close()

        let reopened = try await fixture.open()
        let reader = fixture.owner(reopened)
        let historical = try await reader.historicalDraft(plan.operation, revision: profiles.revision,
            scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(historical?.profiles, profiles)
        XCTAssertEqual(historical?.hasExactFileBindings, true)
        let retained = try await reader.historicalProfile(fixture.profileID, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(retained?.file, file)
        XCTAssertFalse(String(reflecting: historical).contains(fixture.device.rawValue))
        let page = try await reader.inventory(fixture.query(reopened))
        XCTAssertEqual(page.entries.count, 2)
        XCTAssertTrue(page.entries.allSatisfy { $0.resource.reference == .file(file) })
        guard case .complete(let summary) = page.end else { return XCTFail("Expected exact complete inventory") }
        XCTAssertEqual(summary.scannedCount, 2)
        XCTAssertEqual(summary.inventoryRevision, page.request.query.view.revision.value)
        try await reopened.close()
    }

    func testRetirementRequiresUnassignedUnleasedProfileAndKeepsTombstone() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let file = try await fixture.promote()
        let repository = fixture.owner(store)
        let plan = try fixture.plan()
        let profiles = try fixture.profiles(plan)
        _ = try await repository.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: fixture.revision(store))
        let retained = try await repository.historicalProfile(fixture.profileID, scope: fixture.scope, deadline: fixture.deadline)
        let rowRevision = try XCTUnwrap(retained?.recordRevision)
        func retire() async throws -> CommitReceipt {
            try await repository.retireProfile(fixture.profileID, scope: fixture.scope, operation: fixture.newOperation(),
                batchID: UUID(), expectedRecordRevision: rowRevision, expected: fixture.revision(store), deadline: fixture.deadline)
        }
        try await expectFailure(.userRejected) { _ = try await retire() }

        do {
            _ = try await repository.releaseDraft(plan.operation, revision: profiles.revision, scope: fixture.scope,
                operation: fixture.newOperation(), batchID: UUID(), expectedRecordRevision: 1,
                expected: fixture.revision(store), deadline: fixture.deadline)
        } catch {
            XCTFail("Unheld draft could not be released: \(error)")
            return
        }
        let read = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: fixture.fileScope)
        guard case .readLease(let lease) = read.outcome else { return XCTFail("Expected the existing protected file lease") }
        try await expectFailure(.userRejected) { _ = try await retire() }
        try await fixture.files.withBorrowedFile(lease, authorization: fixture.fileScope) {
            XCTAssertEqual(Data($0), fixture.source.bytes)
        }
        do {
            let retirement = try await retire()
            XCTAssertEqual(retirement.disposition, .committed)
        } catch {
            XCTFail("Unassigned profile could not retire after its read drained: \(error)")
            return
        }
        let retired = try await repository.historicalProfile(fixture.profileID, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(retired?.retired, true)
        XCTAssertEqual(retired?.file, file)
        let page = try await repository.inventory(fixture.query(store))
        guard case .retained? = page.entries.first?.source else { return XCTFail("Tombstone must keep the original file") }
        XCTAssertEqual(page.entries.count, 1)
        try await expectFailure(.conflictingIdentity) {
            _ = try await repository.retain(fixture.candidate(), file: file, batchID: UUID(),
                expected: fixture.revision(store), deadline: fixture.deadline)
        }
        try await store.close()
    }

    func testActualJournalHoldRefusesReleaseEvenAfterInventoryRead() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let file = try await fixture.promote()
        let repository = fixture.owner(store)
        let plan = try fixture.plan()
        let profiles = try fixture.profiles(plan)
        _ = try await repository.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: fixture.revision(store))
        let operation = try fixture.installPlan()
        let pending = try OperationSnapshot(plan: operation, attemptID: .init(UUID()))
        let resource = try RecoveryResource(partition: fixture.partition(), reference: .file(file))
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(.admit(plan: operation, initialSnapshot: pending), owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .replace([resource])))
        let observed = try await repository.inventory(fixture.query(store))
        XCTAssertEqual(observed.entries.count, 2)
        try await expectFailure(.userRejected) {
            _ = try await repository.releaseDraft(plan.operation, revision: profiles.revision, scope: fixture.scope,
                operation: fixture.newOperation(), batchID: UUID(), expectedRecordRevision: 1,
                expected: fixture.revision(store), deadline: fixture.deadline)
        }
        let oldDraft = try await repository.historicalDraft(plan.operation, revision: profiles.revision,
            scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(oldDraft?.profiles, profiles)
        try await store.close()
    }

    func testMatchedAndUncertainStoreResultsNeverPublishHalfAnAssignment() async throws {
        for fault in [PrivateStoreFault.unknownBeforeSave, .unknownAfterSave] {
            let fixture = try ProvisioningRepositoryFixture()
            defer { fixture.cleanup() }
            let store = try await fixture.open(fault: fault)
            let file = try await fixture.promote()
            let plan = try fixture.plan()
            let profiles = try fixture.profiles(plan)
            let repository = fixture.owner(store)
            let initial = try await fixture.revision(store)
            let result = try await repository.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: initial)
            let draft = try await repository.historicalDraft(plan.operation, revision: profiles.revision,
                scope: fixture.scope, deadline: fixture.deadline)
            let profile = try await repository.historicalProfile(fixture.profileID, scope: fixture.scope, deadline: fixture.deadline)
            if fault == .unknownAfterSave {
                XCTAssertEqual(result.disposition, .committed)
                XCTAssertEqual(draft?.profiles, profiles)
                XCTAssertEqual(profile?.file, file)
            } else {
                guard case .unknown(let failure) = result.disposition else { return XCTFail("Expected reconciliation") }
                XCTAssertEqual(failure.retry, .afterReconciliation)
                XCTAssertNil(draft)
                XCTAssertNil(profile)
                let revision = try await fixture.revision(store)
                XCTAssertEqual(revision, initial)
            }
            try await store.close()
        }
    }

    func testRejectedFileScopeAndStaleWritePreserveCurrentRevision() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let file = try await fixture.promote()
        let repository = fixture.owner(store)
        let initial = try await fixture.revision(store)
        let missing = try ProtectedFileReference(id: UUID(), rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, digest: file.digest, byteCount: file.byteCount, revision: file.revision)
        do {
            _ = try await repository.retain(fixture.candidate(), file: missing, batchID: UUID(),
                expected: initial, deadline: fixture.deadline)
            XCTFail("Unverified file became an owner record")
        } catch let failure as Failure {
            XCTAssertFalse(String(reflecting: failure).contains(missing.id.uuidString))
        }
        let untouched = try await fixture.revision(store)
        XCTAssertEqual(untouched, initial)
        let saved = try await repository.retain(fixture.candidate(), file: file, batchID: UUID(),
            expected: initial, deadline: fixture.deadline)
        XCTAssertEqual(saved.disposition, .committed)
        try await expectFailure(.staleGeneration) {
            _ = try await repository.retain(fixture.candidate(), file: file, batchID: UUID(),
                expected: initial, deadline: fixture.deadline)
        }
        let foreign = try fixture.foreignTeam()
        let isolated = try await repository.historicalProfile(fixture.profileID, scope: foreign, deadline: fixture.deadline)
        XCTAssertNil(isolated)
        try await store.close()
    }

    func testLegacyRowsAreHistoricalUntilExplicitExactFileMigration() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let legacy = try StoreSchema(id: fixture.schema.id, version: PrivateStore.deviceLifecycleWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        let old = try await fixture.open(schema: legacy)
        let plan = try fixture.plan()
        let profiles = try fixture.profiles(plan)
        let mutation = try OwnerMutationPlan(id: UUID(), owner: .provisioning, operation: plan.operation,
            scope: fixture.scope.scope, generations: fixture.scope.generations, deadline: fixture.deadline,
            mutations: [.upsert(.profileSet(profiles))])
        _ = try await old.commit(.ownerChanges(mutation), expectedRevision: fixture.revision(old))
        try await old.close()

        let upgraded = try await fixture.open()
        let owner = fixture.owner(upgraded)
        let history = try await owner.historicalDraft(plan.operation, revision: profiles.revision,
            scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(history?.profiles, profiles)
        XCTAssertEqual(history?.hasExactFileBindings, false)
        let incomplete = try await owner.inventory(fixture.query(upgraded))
        XCTAssertEqual(incomplete.end, .incomplete(.unknownOwner))
        let file = try await fixture.promote()
        _ = try await owner.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: fixture.revision(upgraded))
        let complete = try await owner.inventory(fixture.query(upgraded))
        guard case .complete = complete.end else { return XCTFail("Expected explicit exact digest binding after migration") }
        XCTAssertEqual(complete.entries.count, 2)
        try await upgraded.close()
        let older = fixture.makeStore()
        let readiness = try await older.open(legacy)
        XCTAssertEqual(readiness, .unsupportedSchema(actualVersion: fixture.schema.version))
        try await older.close()
    }

    func testOwnerPagesCarryTheirExactRevisionAndOnlyTerminalCoverage() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let file = try await fixture.promote()
        let pageSize = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        for _ in 0..<pageSize {
            let plan = try fixture.plan(operation: fixture.newOperation())
            _ = try await owner.save(fixture.profiles(plan), against: plan, protectedFiles: [file],
                batchID: UUID(), expected: fixture.revision(store))
        }
        let first = try await owner.inventory(fixture.query(store))
        XCTAssertEqual(first.entries.count, pageSize)
        guard case .next(let cursor) = first.end else { return XCTFail("Expected a bounded continuation") }
        let forged = try RecoveryInventoryCursor(id: UUID(), query: cursor.query, scannedCount: cursor.scannedCount,
                                                 inventoryRevision: cursor.inventoryRevision)
        try await expectFailure(.staleGeneration) {
            _ = try await owner.inventory(RecoveryInventoryRequest(query: first.request.query, after: forged))
        }
        let request = try RecoveryInventoryRequest(query: first.request.query, after: cursor)
        let last = try await owner.inventory(request)
        XCTAssertEqual(last.entries.count, 1)
        XCTAssertTrue(Set(first.entries).isDisjoint(with: last.entries))
        guard case .complete(let terminal) = last.end else { return XCTFail("Expected complete owner coverage") }
        XCTAssertEqual(terminal.scannedCount, UInt64(pageSize + 1))
        let plan = try fixture.plan(operation: fixture.newOperation())
        _ = try await owner.save(fixture.profiles(plan), against: plan, protectedFiles: [file],
            batchID: UUID(), expected: fixture.revision(store))
        try await expectFailure(.staleGeneration) { _ = try await owner.inventory(request) }
        try await store.close()
    }

    func testCancellationDeadlineAndStorageRollbackDoNotPublishOwnerMetadata() async throws {
        let fixture = try ProvisioningRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open(fault: .failAfterFirstMutation)
        let file = try await fixture.promote()
        let owner = fixture.owner(store)
        let plan = try fixture.plan()
        let profiles = try fixture.profiles(plan)
        let initial = try await fixture.revision(store)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await owner.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: initial)
        }
        try await expectFailure(.cancelled) { _ = try await cancelled.value }
        try await expectFailure(.deadlineExceeded) {
            _ = try await owner.retain(fixture.candidate(), file: file, batchID: UUID(), expected: initial,
                deadline: .init(instant: fixture.clock.now()))
        }
        try await expectFailure(.persistenceFailure) {
            _ = try await owner.save(profiles, against: plan, protectedFiles: [file], batchID: UUID(), expected: initial)
        }
        let revision = try await fixture.revision(store)
        let draft = try await owner.historicalDraft(plan.operation, revision: profiles.revision, scope: fixture.scope,
            deadline: fixture.deadline)
        XCTAssertEqual(revision, initial)
        XCTAssertNil(draft)
        let read = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: fixture.fileScope)
        guard case .readLease = read.outcome else { return XCTFail("Last-good file must remain intact") }
        try await store.close()
    }

    private func expectFailure(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               _ body: () async throws -> Void) async throws {
        do {
            try await body()
            XCTFail("Expected typed refusal", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
        }
    }
}

private struct ProvisioningRepositoryFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let root: URL
    let installation = InstallationID(UUID())
    let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    let clock = ProvisioningRepositoryClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))
    let scope: AccountTeamScope
    let fileScope: FileScope
    let schema: StoreSchema
    let source = ProfileFixtureSource()
    let target: BundleTarget
    let device: PortalDeviceIdentifier
    let files: ProtectedFileStore
    let profileID: ProfileID

    init() throws {
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let parent = URL(fileURLWithPath: configured ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
                         isDirectory: true)
        let physical = parent.path.hasPrefix("/var/") ? "/private" + parent.path : parent.path
        root = URL(fileURLWithPath: physical, isDirectory: true).appendingPathComponent("m07-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        scope = try AccountTeamScope(installationID: installation, accountID: .init(UUID()), accountGeneration: .init(rawValue: 1),
            sessionGeneration: .init(rawValue: 2), teamID: .init("FIXTUREM07"), teamGeneration: .init(rawValue: 3))
        fileScope = try FileScope(rootID: UUID(), owner: .provisioning, operation: operation, scope: scope.scope,
            generations: scope.generations, allowedActions: [.write, .rename, .read], deadline: deadline)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.provisioningWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        profileID = try ProfileID(digest: .init(bytes: Data(SHA256.hash(data: source.bytes))))
        target = try BundleTarget(path: .init(rawValue: "Payload/Private.app"), kind: .application,
            originalBundleID: .init("org.example.profile"), effectiveBundleID: .init("org.example.profile.owner"),
            capabilities: [], appGroups: [], entitlements: .init(entries: []))
        device = try PortalDeviceIdentifier(rawValue: "private-profile-fixture-device")
        files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
                                  sourceAccess: source, clock: clock)
    }

    var team: AccountTeamKey { AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!) }
    var cert: CertificateID { CertificateID(digest: profileID.digest) }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func makeStore(_ fault: PrivateStoreFault = .none) -> PrivateStore {
        PrivateStore(rootURL: root, installationID: installation, clock: clock, fault: fault)
    }

    func open(schema: StoreSchema? = nil, fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        let store = makeStore(fault)
        guard case .ready = try await store.open(schema ?? self.schema) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func owner(_ store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: files, rootID: fileScope.rootID, clock: clock,
                               wallNow: { Self.wall })
    }

    func revision(_ store: PrivateStore) async throws -> StoreRevision {
        try await store.revision(for: scope.scope, generations: scope.generations)
    }

    func partition() throws -> RecoveryPartition {
        try RecoveryPartition(family: .provisioningFiles, scope: scope.scope, storage: .files(rootID: fileScope.rootID))
    }

    func query(_ store: PrivateStore) async throws -> RecoveryInventoryRequest {
        let view = try await ResourceRecoveryView(id: UUID(), revision: store.recoveryStoreRevision(schema: schema), deadline: deadline)
        return try RecoveryInventoryRequest(query: .init(view: view, target: .owner(partition())))
    }

    func newOperation() -> OperationIdentity {
        OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }

    func foreignTeam() throws -> AccountTeamScope {
        try AccountTeamScope(installationID: installation, accountID: .init(UUID()), accountGeneration: .init(rawValue: 1),
            sessionGeneration: .init(rawValue: 2), teamID: .init("FIXTUREM07"), teamGeneration: .init(rawValue: 3))
    }

    func promote() async throws -> ProtectedFileReference {
        let id = UUID()
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: profileID.digest), kind: .init("profile")),
            byteCount: UInt64(source.bytes.count), storageReferenceID: UUID())
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: operation, scope: scope.scope,
            generations: scope.generations, digest: profileID.digest, byteCount: artifact.byteCount, deadline: deadline)
        let staged = try await files.files(.stage(stage), authorization: fileScope)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let receipt = try await files.files(.promote(file, expectedRevision: file.revision), authorization: fileScope)
        guard case .promoted(let file) = receipt.outcome else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    func profile() throws -> ProvisioningProfile {
        try ProvisioningProfile(profileID: profileID, profileUUID: operation.operationID.rawValue, accountTeam: team,
            bundlePattern: .exact(target.effectiveBundleID), createdAt: Self.wall.addingTimeInterval(-30),
            expiresAt: Self.wall.addingTimeInterval(3600), certificateIDs: [cert], deviceIdentifiers: [device],
            appGroups: [], capabilities: [], entitlements: target.entitlements, signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: Self.wall),
            externalRevision: nil)
    }

    func candidate() throws -> ProfileCandidate {
        let input = try ProfileInput(referenceID: UUID(), expectedDigest: profileID, scope: scope,
            operation: operation, deadline: deadline)
        return try ProfileCandidate(input: input, target: target, profile: profile(), at: clock.now())
    }

    func plan(operation: OperationIdentity? = nil) throws -> BundleAuthorizationPlan {
        let operation = operation ?? self.operation
        let identityID = IdentityID(operation.attemptID.rawValue)
        let signingKey = SigningIdentityKey(certificateID: cert, keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: profileID.digest), accountTeam: team)
        let keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        let selection = try IdentitySelection(identityID: identityID, signingKey: signingKey, keyOwner: .team(team),
            keyGenerations: keyGenerations, policy: .init(use: .appleService, requiresTrustedIssuer: false,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: cert, publicKeyFingerprint: signingKey.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: .init("certificate-fixture"),
            validity: .init(notBefore: Self.wall.addingTimeInterval(-10), notAfter: Self.wall.addingTimeInterval(3600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .serviceAcknowledged, observedAt: Self.wall))
        let report = try IdentityReport(identityID: identityID, signingKey: signingKey, keyOwner: .team(team), scope: scope.scope,
            generations: keyGenerations, revision: .init(rawValue: 1), lifecycleStatus: .active, keyAvailability: .available,
            keyCorrespondence: .verified, certificate: certificate, profileMembership: .init(status: .none, profileIDs: []),
            observedAt: Self.wall)
        let deviceKey = try PortalResourceKey(accountTeam: team, kind: .device, resourceID: device.rawValue)
        let registered = try PortalDeviceDescriptor(key: deviceKey, identifier: device,
            displayName: .init(rawValue: "Synthetic"), status: .enabled, version: .server(.init(rawValue: "v1")))
        let deviceSnapshot = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1),
            page: .init(limit: 10), resources: [.device(registered)], fetchedAt: Self.wall)
        let request = try ProvisionRequest(scope: scope, expectedDevice: device, identity: selection, identityReport: report,
            targetGraph: [target], profileOverrides: [], portalSnapshots: [deviceSnapshot], operation: operation,
            context: context(operation), deadline: deadline)
        return BundleAuthorizationPlan(request: request, planRevision: .init(digest: profileID.digest))
    }

    func profiles(_ plan: BundleAuthorizationPlan) throws -> ProfileSet {
        try ProfileSet(scope: scope, operation: plan.operation, planRevision: plan.planRevision, revision: 1,
            assignments: [.init(targetPath: target.path, profile: profile())],
            receipt: .init(operation: plan.operation, scope: scope, outcome: .noEffect, certainty: .unavailable, recovery: .none))
    }

    func installPlan() throws -> OperationPlan {
        let operation = newOperation()
        return try OperationPlan(kind: .install, context: context(operation), requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: profileID.digest), deadline: deadline)
    }

    private func context(_ operation: OperationIdentity) throws -> FrozenContext {
        try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 1), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground)
    }
}

private struct ProfileFixtureSource: ProtectedFileSourceAccess {
    let bytes = Data("private-provisioning-cms-fixture".utf8)

    func withProtectedFileSource(
        _ source: ProtectedFileSource, authorization: FileScope, using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        try bytes.withUnsafeBytes(body)
    }
}

private struct ProvisioningRepositoryClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 100) }
}
