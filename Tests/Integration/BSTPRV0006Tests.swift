@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTPRV0006Tests: XCTestCase {
    func testInventoryUsesExactDigestAndChecksDeviceTeamCertificateAndTarget() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let compatible = try f.material(1)
        let otherRevision = try f.material(2)
        let wrongDevice = try f.material(3, issue: .wrongDevice)
        let wrongTeam = try f.material(4, issue: .wrongOwner)
        let wrongSigner = try f.material(5, issue: .wrongCertificate)
        let expired = try f.material(6, issue: .expired)
        let unverified = try f.material(7, issue: .untrustedCMS)
        let ineligible = try f.material(8, issue: .missingEntitlement)
        let wrongTarget = try f.material(9, issue: .bundleIdentifierMismatch)
        XCTAssertEqual(compatible.profile.profileUUID, otherRevision.profile.profileUUID)
        let page = [wrongDevice, compatible, wrongTeam, wrongSigner, expired, wrongTarget, otherRevision, unverified, ineligible]
        let owner = ManualProfileOwner()
        let workflow = f.workflow(owner)
        let first = try await workflow.usableProfiles(page, for: f.request())
        let second = try await workflow.usableProfiles(Array(page.reversed()), for: f.request())
        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first), [compatible, otherRevision])
        let expectedIssues: [(ManualProfileAssignment.Material, ProfileValidationIssue)] = [
            (wrongDevice, .wrongDevice), (wrongTeam, .wrongOwner), (wrongSigner, .wrongCertificate),
            (expired, .expired), (unverified, .untrustedCMS), (ineligible, .missingEntitlement),
            (wrongTarget, .bundleIdentifierMismatch)
        ]
        for (material, issue) in expectedIssues {
            let result = try await workflow.inspect(material, for: f.request())
            XCTAssertEqual(result.targetPath, f.main.path)
            XCTAssertEqual(result.profileID, material.profile.profileID)
            XCTAssertEqual(result.issues, [issue])
        }
        let counters = await owner.counters()
        XCTAssertEqual(counters.writes, 0)
        XCTAssertEqual(counters.reads, 0)
    }

    func testAssignReplaceAndRemoveWithoutMutatingAnotherTarget() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let first = try f.material(1)
        let replacement = try f.material(2)
        let extensionProfile = try f.material(3, target: f.extensionTarget)
        let owner = ManualProfileOwner(retained: [first, replacement, extensionProfile])
        let workflow = f.workflow(owner)
        let assignExtension = try f.request(target: f.extensionTarget)
        guard case .committed(let originalExtension, _) = try await workflow.apply(.assign(extensionProfile), to: assignExtension) else {
            return XCTFail("Expected extension commit")
        }
        let assign = try f.request(revision: 1)
        guard case .committed(let saved, let receipt) = try await workflow.apply(.assign(first), to: assign) else {
            return XCTFail("Expected exact assignment")
        }
        XCTAssertEqual(saved.override?.targetPath, f.main.path)
        XCTAssertEqual(saved.override?.profileID, first.profile.profileID)
        XCTAssertEqual(receipt.expectedRevision, assign.expectedRevision)
        guard case .unchanged(let observed) = try await workflow.apply(.assign(first), to: f.request(revision: 2)) else {
            return XCTFail("The unchanged edit advanced the revision")
        }
        XCTAssertEqual(observed, saved)
        guard case .committed(let changed, _) = try await workflow.apply(.assign(replacement), to: f.request(revision: 2)) else {
            return XCTFail("Expected exact replacement")
        }
        XCTAssertEqual(changed.material, replacement)
        guard case .committed(let removed, _) = try await workflow.apply(.remove, to: f.request(revision: 3)) else {
            return XCTFail("Expected exact removal")
        }
        XCTAssertNil(removed.override)
        XCTAssertEqual(removed.revision.value, 4)
        let untouched = await owner.material(at: f.extensionTarget.path)
        XCTAssertEqual(untouched, originalExtension.material)
        await f.expect(.staleGeneration) { _ = try await workflow.apply(.assign(first), to: assign) }
        let counters = await owner.counters()
        XCTAssertEqual(counters.writes, 4)
    }

    func testRejectsForgedAndIneligibleSelectionsAndUnrelatedTargetBeforeWrite() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let good = try f.material(1)
        let unrelatedBytes = try f.material(2)
        let fourIssues: [ProfileValidationIssue] = [.wrongDevice, .wrongOwner, .wrongCertificate, .bundleIdentifierMismatch]
        let wrong = try fourIssues.enumerated().map { try f.material(UInt8(10 + $0.offset), issue: $0.element) }
        let owner = ManualProfileOwner(retained: [good] + wrong)
        let workflow = f.workflow(owner)
        let request = try f.request()
        for material in wrong {
            await f.expect(.userRejected) { _ = try await workflow.apply(.assign(material), to: request) }
        }
        await f.expect(.staleGeneration) { _ = try await workflow.apply(.assign(unrelatedBytes), to: request) }
        let wrongFile = ManualProfileAssignment.Material(profile: good.profile, file: unrelatedBytes.file)
        await f.expect(.integrityFailure) { _ = try await workflow.apply(.assign(wrongFile), to: request) }
        let target = try BundleTarget(path: .init(rawValue: "Payload/Other.app"), kind: .application,
            originalBundleID: .init("example.foreign"), effectiveBundleID: .init("example.foreign"),
            entitlements: .init(entries: []))
        XCTAssertThrowsError(try f.request(target: target)) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        let counters = await owner.counters()
        XCTAssertEqual(counters.writes, 0)
    }

    func testBoundedInventoryRejectsDuplicateDigestAndCrossScopeFile() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let good = try f.material(1)
        let owner = ManualProfileOwner()
        let workflow = f.workflow(owner)
        let request = try f.request()
        await f.expect(.invalidInput) { _ = try await workflow.usableProfiles([good, good], for: request) }
        let full = try (1...ProfileSet.maximumAssignments).map { try f.material(UInt8($0)) }
        let supported = try await workflow.usableProfiles(full, for: request)
        XCTAssertEqual(supported.count, full.count)
        let overLimit = try f.material(255)
        await f.expect(.invalidInput) { _ = try await workflow.usableProfiles(full + [overLimit], for: request) }
        let foreign = try f.material(2, fileScope: Scope(installationID: .init(UUID())))
        await f.expect(.integrityFailure) { _ = try await workflow.usableProfiles([foreign], for: request) }
    }

    func testStorageRejectionPreservesTheLastGoodOverride() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let good = try f.material(1)
        let owner = ManualProfileOwner(prior: [f.main.path: good], scenario: .reject)
        await f.expect(.persistenceFailure) { _ = try await f.workflow(owner).apply(.remove, to: f.request()) }
        let current = await owner.material(at: f.main.path)
        let counters = await owner.counters()
        XCTAssertEqual(current, good)
        XCTAssertEqual(counters.revision, 0)
        XCTAssertEqual(counters.writes, 1)
    }

    func testUnknownReceiptAndMissingReadbackKeepOriginalIntentForReconciliation() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let good = try f.material(1)
        for scenario in [ManualProfileOwner.Scenario.unknown, .absentReadback, .staleReadback] {
            let owner = ManualProfileOwner(retained: [good], scenario: scenario)
            let request = try f.request()
            let intended = ManualProfileAssignment.Edit.assign(good)
            guard case .recoveryRequired(let original, let edit, let receipt, let issue) =
                    try await f.workflow(owner).apply(intended, to: request) else {
                return XCTFail("Expected recovery for an unconfirmed assignment")
            }
            XCTAssertEqual(original, request)
            XCTAssertEqual(edit, intended)
            XCTAssertEqual(receipt?.batchID, request.batchID)
            XCTAssertEqual(issue.code, scenario == .unknown ? .unknownOutcome
                           : scenario == .staleReadback ? .staleGeneration : .integrityFailure)
            let counters = await owner.counters()
            XCTAssertEqual(counters.writes, 1)
        }
    }

    func testCancellationAndExpiredDeadlinePreventOwnerReadsAndEdits() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let owner = ManualProfileOwner()
        let normal = f.workflow(owner)
        let request = try f.request()
        let alreadyCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await normal.apply(.remove, to: request)
                return nil as FailureCode?
            } catch {
                return (error as? Failure)?.code
            }
        }
        let cancelled = await alreadyCancelled.value
        XCTAssertEqual(cancelled, .cancelled)
        await f.expect(.deadlineExceeded) { _ = try await f.workflow(owner, clock: ManualProfileExpiredClock()).apply(.remove, to: request) }
        let afterRead = Task {
            do {
                _ = try await f.workflow(owner, read: { req, revision in
                    let result = try await owner.read(req, revision: revision)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return result
                }).apply(.remove, to: request)
                return nil as FailureCode?
            } catch {
                return (error as? Failure)?.code
            }
        }
        let postReadCancellation = await afterRead.value
        XCTAssertEqual(postReadCancellation, .cancelled)
        let counters = await owner.counters()
        XCTAssertEqual(counters.reads, 1)
        XCTAssertEqual(counters.writes, 0)
    }

    func testImportPersistsExactProtectedMaterialAndReopensWithoutAnAssignment() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let store = try await f.base.open(version: f.schema.version)
        let request = try f.request()
        let bytes = Data("profile assignment synthetic CMS".utf8)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let profile = try f.profile(.init(digest: digest))
        let file = try await f.stage(bytes, digest: digest)
        let input = try ProfileInput(referenceID: UUID(), expectedDigest: profile.profileID,
            scope: f.scope, operation: f.operation, deadline: f.base.deadline)
        let repository = f.repository(store)
        let workflow = ManualProfileAssignment(clock: f.base.clock, wallTime: { ManualProfileFixture.wall },
            requireCurrent: { _ in },
            read: { _, _ in throw CocoaError(.featureUnsupported) },
            retainedProfile: { id, req, rev in
                try await f.readProfile(id, req, rev, store: store)
            },
            write: { _, _ in throw CocoaError(.featureUnsupported) })
        let importer = ManualProfileImport(profile: profile)
        guard case .retained(let material, let receipt) = try await workflow.importRetained(
            input, for: request, using: importer, stagedFile: { _ in file },
            retain: { candidate, file, request in
                try await repository.retain(candidate, file: file, batchID: request.batchID,
                    expected: request.expectedRevision, deadline: request.plan.deadline)
            }) else { return XCTFail("Import did not confirm the retained profile") }
        XCTAssertEqual(material.file, file)
        XCTAssertEqual(receipt.resultingRevision?.value, 1)
        try await store.close()
        let reopened = try await f.base.open(version: f.schema.version)
        let prior = try await f.repository(reopened).historicalProfile(profile.profileID, scope: f.scope,
                                                                      deadline: f.base.deadline)
        XCTAssertEqual(prior?.profile, profile)
        XCTAssertEqual(prior?.file, file)
        let binding = try await f.repository(reopened).historicalDraft(f.operation, revision: 1, scope: f.scope, deadline: f.base.deadline)
        XCTAssertNil(binding)
        try await reopened.close()
    }

    func testImportChecksTheInputDeadlineAfterWaitingForCurrentScope() async throws {
        let f = try ManualProfileFixture()
        defer { f.base.cleanup() }
        let material = try f.material(1)
        let request = try f.request()
        let input = try ProfileInput(referenceID: UUID(), expectedDigest: material.profile.profileID,
            scope: f.scope, operation: f.operation, deadline: .init(instant: .init(uptimeNanoseconds: 20)))
        let clock = ManualProfileAdvancingClock()
        let workflow = ManualProfileAssignment(clock: clock, wallTime: { ManualProfileFixture.wall },
            requireCurrent: { _ in clock.advance() },
            read: { _, _ in throw CocoaError(.featureUnsupported) },
            retainedProfile: { _, _, _ in throw CocoaError(.featureUnsupported) },
            write: { _, _ in throw CocoaError(.featureUnsupported) })
        await f.expect(.deadlineExceeded) {
            _ = try await workflow.importRetained(input, for: request, using: ManualProfileImport(profile: material.profile),
                stagedFile: { _ in throw CocoaError(.featureUnsupported) },
                retain: { _, _, _ in throw CocoaError(.featureUnsupported) })
        }
    }
}

private struct ManualProfileFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let base: ArtifactRepositoryFixture
    let scope: AccountTeamScope
    let operation: OperationIdentity
    let schema: StoreSchema
    let main: BundleTarget
    let extensionTarget: BundleTarget
    let plan: BundleAuthorizationPlan
    let team: AccountTeamKey
    let profileUUID = UUID()
    private let source: ManualProfileFileSource

    init() throws {
        let base = try ArtifactRepositoryFixture(teamScoped: true)
        self.base = base
        scope = try XCTUnwrap(base.team)
        team = AccountTeamKey(accountID: scope.accountID, appleTeamID: try XCTUnwrap(scope.teamID))
        operation = base.newOperation()
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        source = ManualProfileFileSource()
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        let identifier = "org.example.private.application"
        let requirements = try ProvisioningEntitlements(entries: [.init(key: "profile-private-entitlement", value: .boolean(true))])
        main = try BundleTarget(path: path, kind: .application, originalBundleID: .init(identifier),
            effectiveBundleID: .init(identifier), entitlements: requirements)
        extensionTarget = try BundleTarget(path: .init(rawValue: path.rawValue + "/PlugIns/Private.appex"),
            kind: .appExtension, parentPath: path, originalBundleID: .init(identifier + ".extension"),
            effectiveBundleID: .init(identifier + ".extension"), entitlements: requirements)
        let fingerprint = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7f, count: 32))
        let key = SigningIdentityKey(certificateID: .init(digest: fingerprint), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: fingerprint), accountTeam: team)
        let generations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        let identity = try IdentitySelection(identityID: .init(UUID()), signingKey: key, keyOwner: .team(team),
            keyGenerations: generations, policy: .init(use: .appleService, requiresTrustedIssuer: true,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: key.certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: .init(notBefore: Self.wall.addingTimeInterval(-30), notAfter: Self.wall.addingTimeInterval(600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: Self.wall))
        let report = try IdentityReport(identityID: identity.identityID, signingKey: key, keyOwner: identity.keyOwner,
            scope: scope.scope, generations: generations, revision: .init(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: certificate,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: Self.wall)
        let device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-KEY"),
            identifier: .init(rawValue: "PRIVATE-PROFILE-DEVICE"), displayName: .init(rawValue: "Fixture"),
            status: .enabled, version: .unversioned)
        let snapshot = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1), page: .init(),
            resources: [.device(device)], fetchedAt: Self.wall)
        let context = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 0), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(profile: .init(digest: fingerprint)))
        let request = try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: identity,
            identityReport: report, targetGraph: [main, extensionTarget], portalSnapshots: [snapshot],
            operation: operation, context: context, deadline: base.deadline)
        plan = BundleAuthorizationPlan(request: request, planRevision: .init(digest: fingerprint))
    }

    func request(revision: UInt64 = 0, target: BundleTarget? = nil) throws -> ManualProfileAssignment.Request {
        try .init(plan: plan, subject: .draft, target: target ?? main, expectedRevision: .init(schemaID: schema.id,
            schemaVersion: schema.version, scope: scope.scope, generations: scope.generations, value: revision), batchID: UUID())
    }

    func profile(_ id: ProfileID, issue: ProfileValidationIssue? = nil, target: BundleTarget? = nil) throws -> ProvisioningProfile {
        let target = target ?? main
        let other = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x14, count: 32))
        let exact = issue == .bundleIdentifierMismatch ? try EffectiveBundleID("org.example.unrelated") : target.effectiveBundleID
        let permitted = issue == .wrongOwner ? AccountTeamKey(accountID: team.accountID, appleTeamID: try .init("FIXTUREALT")) : team
        return try ProvisioningProfile(profileID: id, profileUUID: profileUUID, accountTeam: permitted, bundlePattern: .exact(exact),
            createdAt: Self.wall.addingTimeInterval(-20), expiresAt: Self.wall.addingTimeInterval(issue == .expired ? -1 : 500),
            certificateIDs: [issue == .wrongCertificate ? .init(digest: other) : plan.identity.signingKey.certificateID],
            deviceIdentifiers: issue == .wrongDevice ? [] : [plan.expectedDevice], appGroups: [], capabilities: [],
            entitlements: issue == .missingEntitlement ? .init(entries: []) : target.entitlements,
            signatureTrust: issue == .untrustedCMS ? .unverified : .cryptographicallyVerified,
            trustEvidence: issue == .untrustedCMS ? nil : .init(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: Self.wall))
    }

    func material(_ byte: UInt8, issue: ProfileValidationIssue? = nil, target: BundleTarget? = nil,
                  fileScope: Scope? = nil) throws -> ManualProfileAssignment.Material {
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: byte, count: 32))
        let file = try ProtectedFileReference(id: UUID(), rootID: base.rootID, owner: .provisioning,
            operation: operation, scope: fileScope ?? scope.scope, generations: scope.generations, digest: digest,
            byteCount: 34, revision: 1)
        return try .init(profile: profile(.init(digest: digest), issue: issue, target: target), file: file)
    }

    func workflow(_ owner: ManualProfileOwner, clock: any MonotonicClock = ArtifactRepositoryClock(),
                  read: (@Sendable (ManualProfileAssignment.Request, StoreRevision) async throws -> ManualProfileAssignment.Assignment)? = nil)
        -> ManualProfileAssignment {
        ManualProfileAssignment(clock: clock, wallTime: { Self.wall }, requireCurrent: { _ in },
            read: read ?? { try await owner.read($0, revision: $1) },
            retainedProfile: { id, _, _ in await owner.retained[id] },
            write: { try await owner.write($0, edit: $1) })
    }

    func expect(_ code: FailureCode, _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed refusal", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains("PRIVATE-PROFILE-DEVICE"), file: file, line: line)
                XCTAssertFalse(output.contains("org.example.private.application"), file: file, line: line)
            }
        }
    }

    private var files: ProtectedFileStore {
        ProtectedFileStore(rootURL: base.root.appendingPathComponent("profile-files"), installationID: base.installation,
                           sourceAccess: source, clock: base.clock)
    }

    func stage(_ bytes: Data, digest: ByStoreDomain.SHA256Digest) async throws -> ProtectedFileReference {
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("mobileprovision")),
            byteCount: UInt64(bytes.count), storageReferenceID: UUID())
        source.set(bytes)
        let stage = try ProtectedFileStage(id: UUID(), source: .artifact(artifact), operation: operation, scope: scope.scope,
            generations: scope.generations, digest: digest, byteCount: artifact.byteCount, deadline: base.deadline)
        let grant = try FileScope(rootID: base.rootID, owner: .provisioning, operation: operation,
            scope: scope.scope, generations: scope.generations, allowedActions: [.write, .rename], deadline: base.deadline)
        let store = files
        guard case .staged(let file) = try await store.files(.stage(stage), authorization: grant).outcome,
              case .promoted(let retained) = try await store.files(.promote(file, expectedRevision: file.revision),
                                                                   authorization: grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        return retained
    }

    func repository(_ store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: files, rootID: base.rootID,
            clock: base.clock, wallNow: { Self.wall })
    }

    func readProfile(_ id: ProfileID, _ request: ManualProfileAssignment.Request, _ revision: StoreRevision,
                     store: PrivateStore) async throws -> ManualProfileAssignment.Material? {
        let actual = try await store.recoveryStoreRevision(schema: schema)
        guard actual.value == revision.value else { throw ManualProfileOwner.failure(.staleGeneration, request) }
        guard let value = try await repository(store).historicalProfile(id, scope: scope, deadline: base.deadline),
              !value.retired else { return nil }
        return .init(profile: value.profile, file: value.file)
    }
}

private actor ManualProfileOwner {
    enum Scenario { case normal, reject, unknown, absentReadback, staleReadback }

    let retained: [ProfileID: ManualProfileAssignment.Material]
    private let scenario: Scenario
    private var values: [BundleRelativePath: ManualProfileAssignment.Material]
    private var writeCount = 0
    private var readCount = 0
    private var revision: UInt64 = 0

    init(prior: [BundleRelativePath: ManualProfileAssignment.Material] = [:],
         retained: [ManualProfileAssignment.Material] = [], scenario: Scenario = .normal) {
        values = prior
        self.retained = Dictionary(uniqueKeysWithValues: retained.map { ($0.profile.profileID, $0) })
        self.scenario = scenario
    }

    func read(_ request: ManualProfileAssignment.Request, revision expected: StoreRevision) throws -> ManualProfileAssignment.Assignment {
        readCount += 1
        guard revision == expected.value else { throw Self.failure(.staleGeneration, request) }
        let material = scenario == .absentReadback && revision > 0 ? nil : values[request.target.path]
        return .init(request: request,
            revision: scenario == .staleReadback && revision > 0 ? request.expectedRevision : expected, material: material)
    }

    func write(_ request: ManualProfileAssignment.Request, edit: ManualProfileAssignment.Edit) throws -> CommitReceipt {
        writeCount += 1
        let plan = request.plan
        let expected = request.expectedRevision
        let next = try expected.successor()
        guard expected.value == revision else { throw Self.failure(.staleGeneration, request) }
        if scenario == .reject { throw Self.failure(.persistenceFailure, request) }
        let key = StoreRecordKey.profileSet(operation: plan.operation, revision: next.value)
        let batch = try OwnerMutationPlan(id: request.batchID, owner: .provisioning, operation: plan.operation,
            scope: plan.scope.scope, generations: plan.scope.generations, deadline: plan.deadline,
            mutations: [.remove(key, expectedRecordRevision: 1)])
        if scenario == .unknown {
            return try .init(batch: .ownerChanges(batch), expectedRevision: expected, resultingRevision: nil,
                             disposition: .unknown(Self.failure(.unknownOutcome, request)))
        }
        switch edit {
        case .assign(let material): values[request.target.path] = material
        case .remove: values[request.target.path] = nil
        }
        revision = next.value
        return try .init(batch: .ownerChanges(batch), expectedRevision: expected, resultingRevision: next, disposition: .committed)
    }

    func material(at path: BundleRelativePath) -> ManualProfileAssignment.Material? { values[path] }
    func counters() -> (reads: Int, writes: Int, revision: UInt64) { (readCount, writeCount, revision) }

    static func failure(_ code: FailureCode, _ request: ManualProfileAssignment.Request) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: uncertain ? .afterReconciliation : .never, effectCertainty: uncertain ? .unknown : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: request.plan.operation.operationID, attemptID: request.plan.operation.attemptID,
            scope: request.plan.scope.scope)
    }
}

private struct ManualProfileImport: ProvisioningPort {
    let profile: ProvisioningProfile

    func importCandidate(_ input: ProfileInput, target: BundleTarget) async throws -> ProfileCandidate {
        try .init(input: input, target: target, profile: profile, at: ArtifactRepositoryClock().now())
    }

    func plan(_ request: ProvisionRequest, session: SessionLease) async throws -> ProvisionPlan { throw CocoaError(.featureUnsupported) }
    func acquire(_ plan: ProvisionPlan, session: SessionLease) async throws -> ProfileSet { throw CocoaError(.featureUnsupported) }
    func validate(_ profiles: ProfileSet, against plan: BundleAuthorizationPlan) async throws -> ProfileValidation {
        throw CocoaError(.featureUnsupported)
    }
    func renew(_ binding: InstalledProfileBinding, session: SessionLease) async throws -> ProfileRenewalPlan {
        throw CocoaError(.featureUnsupported)
    }
    func assign(_ candidate: ProfileCandidate, to target: BundleTarget) async throws { throw CocoaError(.featureUnsupported) }
}

private struct ManualProfileExpiredClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20_000_000_000) }
}

private final class ManualProfileAdvancingClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: lock.withLock { time }) }
    func advance() { lock.withLock { time = 30 } }
}

private final class ManualProfileFileSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func set(_ bytes: Data) { lock.withLock { self.bytes = bytes } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact = source, let payload = lock.withLock({ bytes }) else { throw CocoaError(.fileReadNoSuchFile) }
        try payload.withUnsafeBytes(body)
    }
}
