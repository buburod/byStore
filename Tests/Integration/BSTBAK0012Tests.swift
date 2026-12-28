import ByStoreDomain
import ByStoreWidgetShared
import ByStoreWorkflows
import CryptoKit
import Darwin
import Foundation
import XCTest

@MainActor
final class BSTBAK0012Tests: XCTestCase {
    func testVerifiedHelperManifestReportsHiddenInboxAndUnreadableBytes() async throws {
        let f = try ContentFixture()
        let files = try ScopedContentFixture()
        defer { files.cleanup() }
        try Data("keep".utf8).write(to: files.documents.appendingPathComponent("document"))
        try Data("private".utf8).write(to: files.documents.appendingPathComponent(".hidden"))
        try FileManager.default.createDirectory(at: files.documents.appendingPathComponent("Inbox"),
                                                withIntermediateDirectories: false)
        let unreadable = files.library.appendingPathComponent("locked")
        try Data("locked data".utf8).write(to: unreadable)
        XCTAssertEqual(chmod(unreadable.path, 0), 0)
        defer { _ = chmod(unreadable.path, 0o600) }
        try Data("group".utf8).write(to: files.group.appendingPathComponent("shared"))

        let (receipt, readback) = try await f.capture(files)
        XCTAssertEqual(readback.omissions.map(\.reason), [.hidden, .inbox, .unreadable])
        XCTAssertEqual(readback.omissions.map(\.byteCount), [7, nil, 11])
        let first = try await f.inspect(receipt, readback: readback)
        XCTAssertEqual(first.manifest.totalBytes, 9)
        XCTAssertEqual(first.knownOmittedBytes, 18)
        XCTAssertEqual(first.manifest.completeness, .incomplete)
        XCTAssertEqual(first.manifest.exclusions.count, 2)
        XCTAssertEqual(first.manifest.skippedEntries.first?.reason, .permissionDenied)
        XCTAssertFalse(first.mayOfferIncompleteCandidate)

        let allowed = try await f.inspect(receipt, readback: readback, skipNonCopyable: true)
        XCTAssertTrue(allowed.mayOfferIncompleteCandidate)
        XCTAssertEqual(allowed.manifest, first.manifest)
        XCTAssertEqual(try Data(contentsOf: files.documents.appendingPathComponent(".hidden")), Data("private".utf8))
        XCTAssertFalse(String(reflecting: allowed).contains("locked"))
    }

    func testCompleteCandidateOnlyContainsExpectedNonmanagerRoots() async throws {
        let f = try ContentFixture()
        let files = try ScopedContentFixture()
        defer { files.cleanup() }
        try Data("retained".utf8).write(to: files.group.appendingPathComponent("owned"))
        XCTAssertEqual(f.plan.request.roots, [.documents, .library, .appGroup(f.ownerGroup)])
        let (receipt, readback) = try await f.capture(files)
        let result = try await f.inspect(receipt, readback: readback)
        XCTAssertEqual(result.manifest.completeness, .complete)
        XCTAssertEqual(result.manifest.entries.first?.root, .appGroup(f.ownerGroup))
        XCTAssertEqual(result.manifest.entries.first?.byteCount, 8)
        XCTAssertFalse(result.mayOfferIncompleteCandidate)
    }

    func testPolicyExclusionsDoNotAuthorizeCompletenessForTheOriginalPlan() async throws {
        let f = try ContentFixture()
        let files = try ScopedContentFixture()
        defer { files.cleanup() }
        try Data("sentinel".utf8).write(to: files.library.appendingPathComponent(".private-sentinel"))
        let (receipt, readback) = try await f.capture(files)
        let result = try await f.inspect(receipt, readback: readback)
        XCTAssertEqual(result.manifest.completeness, .incomplete)
        XCTAssertTrue(result.mayOfferIncompleteCandidate)
        XCTAssertTrue(result.manifest.skippedEntries.isEmpty)
        XCTAssertEqual(result.manifest.exclusions.first?.path?.rawValue, ".private-sentinel")
        XCTAssertFalse(String(reflecting: result).contains("private-sentinel"))
    }

    func testForeignReceiptConfigurationAndManifestCannotEnterTheOwnerScope() async throws {
        let f = try ContentFixture()
        let receipt = try f.receipt()
        let other = try ContentFixture()
        let readback = f.readback(artifact: receipt.manifestReceipt)
        let otherReceipt = try other.receipt()
        await expect(.staleGeneration, fixture: f) { _ = try await f.inspect(otherReceipt, readback: readback) }
        await expect(.staleGeneration, fixture: f) {
            _ = try await f.workflow { _, _ in
                XCTFail("Foreign settings must not reach protected readback")
                return readback
            }.inspect(receipt, plan: f.plan, configuration: other.configuration(), managerGroup: f.managerGroup.resourceID)
        }
        let wrong = f.readback(artifact: otherReceipt.manifestReceipt)
        await expect(.integrityFailure, fixture: f) { _ = try await f.inspect(receipt, readback: wrong) }
        let manager = f.readback(artifact: receipt.manifestReceipt, roots: [.documents, .library, .appGroup(f.managerGroup)])
        await expect(.integrityFailure, fixture: f) { _ = try await f.inspect(receipt, readback: manager) }
    }

    func testConflictingOrMisclassifiedOmissionsCannotMakeAValidManifest() async throws {
        let f = try ContentFixture()
        let receipt = try f.receipt()
        let entry = try f.entry("Data/file")
        let same = try BackupContentSemantics.Omission(root: .documents, path: .init(rawValue: "data/file"),
                                                       reason: .unreadable, byteCount: 0)
        let ancestor = try BackupContentSemantics.Omission(root: .documents, path: .init(rawValue: "Data"),
                                                           reason: .unsafeLink, byteCount: nil)
        let wrongInbox = try BackupContentSemantics.Omission(root: .library, path: .init(rawValue: "Inbox"),
                                                             reason: .inbox, byteCount: nil)
        for omissions in [[same], [ancestor], [wrongInbox], [ancestor, ancestor]] {
            let readback = f.readback(artifact: receipt.manifestReceipt, entries: [entry], omissions: omissions)
            await expect(.integrityFailure, fixture: f) { _ = try await f.inspect(receipt, readback: readback) }
        }
        let huge = try BackupContentSemantics.Omission(root: .documents, path: .init(rawValue: "a"),
                                                       reason: .locked, byteCount: .max)
        let extra = try BackupContentSemantics.Omission(root: .documents, path: .init(rawValue: "b"),
                                                        reason: .locked, byteCount: 1)
        let overflow = f.readback(artifact: receipt.manifestReceipt, omissions: [huge, extra])
        await expect(.integrityFailure, fixture: f) { _ = try await f.inspect(receipt, readback: overflow) }
    }

    func testReadbackFailureAndDeadlinePreserveTheCandidateBoundary() async throws {
        let f = try ContentFixture()
        let receipt = try f.receipt()
        let readback = f.readback(artifact: receipt.manifestReceipt)
        await expect(.unavailable, fixture: f) {
            _ = try await f.workflow { _, _ in throw ContentFixtureError() }.inspect(receipt, plan: f.plan,
                configuration: f.configuration(), managerGroup: f.managerGroup.resourceID)
        }
        await expect(.deadlineExceeded, fixture: f) {
            _ = try await f.workflow { _, _ in
                f.clock.expire()
                return readback
            }.inspect(receipt, plan: f.plan, configuration: f.configuration(), managerGroup: f.managerGroup.resourceID)
        }
    }

    private func expect(_ code: FailureCode, fixture: ContentFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a scoped backup failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.operationID, fixture.plan.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure?.attemptID, fixture.plan.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-sentinel"), file: file, line: line)
        }
    }
}

private struct ContentFixture: Sendable {
    let ownerGroup: AccountTeamResourceKey
    let managerGroup: AccountTeamResourceKey
    let plan: BackupPlan
    let clock = ContentFixtureClock()

    init() throws {
        let installation = InstallationID(UUID())
        let account = AccountID(UUID())
        let team = AppleTeamID("FIXTURE211")
        let device = DeviceID(UUID())
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.content.target"))
        let revision = try InstalledApplicationRevision(rawValue: 5)
        let id = InstalledAppID(UUID())
        let scope = try Scope(installationID: installation, accountID: account, teamID: team, deviceID: device, appID: .installed(key))
        let accountTeam = AccountTeamKey(accountID: account, appleTeamID: team)
        let ownerGroup = AccountTeamResourceKey(accountTeam: accountTeam, kind: .appGroup, resourceID: .init("group.example.owner"))
        let managerGroup = AccountTeamResourceKey(accountTeam: accountTeam, kind: .appGroup, resourceID: .init("group.example.manager"))
        let application = try InstalledApplicationRecord(installedApplicationID: id, key: key, revision: revision, scope: scope,
            mainBundlePath: .init(rawValue: "Payload/Content.app"), originalMainBundleID: .init("example.content.original"),
            extensions: [], appGroups: [managerGroup, ownerGroup], releaseID: nil, artifactID: nil, manifestID: nil,
            signer: nil, profileBindings: [], version: "1.0", build: "7", installedAt: Date(timeIntervalSince1970: 1),
            activity: .active, evidence: .init(level: .independentlyObserved))
        self.ownerGroup = ownerGroup
        self.managerGroup = managerGroup
        let config = ConfigurationRevision(rawValue: 8)
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
        let selection = try SelectionContext(scope: scope, selectedApplications: [.installed(id: id, key: key, revision: revision)],
            configurationRevision: config, generations: .init(account: .init(rawValue: 1), team: .init(rawValue: 1),
                device: .init(rawValue: 1)), interactionPolicy: .foreground, deadline: deadline)
        let helper = try BackupHelperIdentity(effectiveBundleID: .init("example.content.helper"), version: "1.0",
                                              artifact: contentArtifact(try digest(Data([4])), kind: "ipa", count: 40))
        let request = try BackupRequest(kind: .manual, target: application,
            originalPayload: contentArtifact(try digest(Data([5])), kind: "ipa", count: 80), helper: helper,
            roots: BackupContentSemantics.roots(for: application, managerGroup: managerGroup.resourceID), sourceManifest: nil)
        plan = try BackupPlan(request: request, selection: selection, operation: .init(operationID: .init(UUID()),
            attemptID: .init(UUID())), planVersion: .init(revision: 1, digest: digest(Data([8]))),
            reservedBackupRecordID: .init(UUID()), helperNonce: UUID(), expectedTransferRootID: UUID(), issuedAt: clock.now())
    }

    func configuration(_ enabled: Bool = false) throws -> M12BackupConfiguration {
        let scope = try SettingScope(identity: Scope(installationID: plan.scope.installationID))
        let id = ConfigSnapshotID(scope: scope.identity, schemaVersion: M12Settings.configurationSchemaVersion,
                                  revision: plan.selection.configurationRevision)
        let item = try ConfigurationSetting(identity: .init(id: .init("SET-033"), scope: scope),
                                            value: .init(boolean: enabled), businessOwner: .dataTransfer)
        return try M12BackupConfiguration(snapshot: .init(id: id, scope: scope, settings: [item]),
                                          expectedScope: scope, expectedRevision: id.revision)
    }

    func receipt(manifest: ArtifactRef? = nil) throws -> HelperReceipt {
        let artifact = try manifest ?? contentArtifact(digest(Data([7])), kind: "backup-manifest", count: 10)
        let response = HelperResponse(callbackID: UUID(), operation: plan.operation, helperNonce: plan.helperNonce,
            backupID: BackupID(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: artifact.id.digest.digest)),
            scope: plan.scope, generations: plan.generations, manifestReceipt: artifact)
        return try plan.accept(response, at: clock.now())
    }

    func readback(artifact: ArtifactRef, roots: [BackupDataRoot]? = nil, entries: [BackupManifestEntry] = [],
                  omissions: [BackupContentSemantics.Omission] = []) -> BackupContentSemantics.Readback {
        .init(manifestArtifact: artifact, capturedRoots: roots ?? plan.request.roots, entries: entries,
              omissions: omissions, capturedAt: Date(timeIntervalSince1970: 10), operatingSystemVersion: "17.0",
              profileMappingRevision: 1, groupMappingRevision: 1)
    }

    func workflow(read: @escaping @Sendable (BackupPlan, HelperReceipt) async throws -> BackupContentSemantics.Readback)
        -> BackupContentSemantics {
        BackupContentSemantics(clock: clock, revalidate: { checked in XCTAssertEqual(checked, plan) },
                               readVerifiedCandidate: read)
    }

    func inspect(_ receipt: HelperReceipt, readback: BackupContentSemantics.Readback, skipNonCopyable: Bool = false)
        async throws -> BackupContentSemantics.VerifiedCandidate {
        try await workflow { _, _ in readback }.inspect(receipt, plan: plan, configuration: configuration(skipNonCopyable),
                                                       managerGroup: managerGroup.resourceID)
    }

    func entry(_ path: String) throws -> BackupManifestEntry {
        let digest = try digest(Data())
        return try .init(root: .documents, path: .init(rawValue: path), kind: .file, byteCount: 0,
                         digest: digest, mode: 0o600, content: .init(id: UUID(), byteCount: 0, digest: digest))
    }

    func capture(_ files: ScopedContentFixture) async throws -> (HelperReceipt, BackupContentSemantics.Readback) {
        let binding = HelperTransferDTO.Binding(installationID: plan.scope.installationID.rawValue,
            scopeDigest: String(repeating: "a", count: 64), helperBundleID: plan.helper.effectiveBundleID.rawValue,
            helperVersion: plan.helper.version, transferGroupID: managerGroup.resourceID.rawValue,
            transferRootID: plan.expectedTransferRootID, operationID: plan.operation.operationID.rawValue,
            attemptID: plan.operation.attemptID.rawValue, nonce: plan.helperNonce, expiresAtMilliseconds: 10_000)
        let request = HelperTransferDTO.Request(binding: binding, action: .backup, backupRecordID: plan.reservedBackupRecordID.rawValue)
        let router = HelperRequestRouter(expected: request, currentBinding: { binding }, nowMilliseconds: { 100 }, claim: { _ in true })
        let labels: [String: BackupDataRoot] = ["App/Documents": .documents, "App/Library": .library,
                                               "Groups/group.example.owner": .appGroup(ownerGroup)]
        let result = try await router.stageCopy(HelperTransferDTO.encode(request), callbackID: UUID()) { _ in
            .init(binding: binding, roots: labels.keys.sorted(),
                  source: .containers(["App/Documents": files.documents, "App/Library": files.library,
                                      "Groups/group.example.owner": files.group]), stagingDirectory: files.staging)
        }
        let path = files.staging.appendingPathComponent("candidate/manifest.json")
        let bytes = try Data(contentsOf: path)
        let hash = try digest(bytes)
        XCTAssertEqual(hash.hex, result.capture.receipt.digest)
        XCTAssertEqual(UInt64(bytes.count), result.capture.receipt.byteCount)
        let tree = result.capture.manifest
        let entries = try tree.entries.map { row in
            let root = try XCTUnwrap(labels[row.root])
            let hash = try row.digest.map { try SHA256Digest(hex: $0) } ?? digest(Data())
            let content = try row.kind == .file ? BackupContentReference(id: UUID(), byteCount: row.bytes, digest: hash) : nil
            return try BackupManifestEntry(root: root, path: .init(rawValue: row.path),
                kind: row.kind == .file ? .file : .directory, byteCount: row.bytes, digest: hash, mode: row.mode, content: content)
        }
        let omissions = try tree.omissions.map { row in
            let reason: BackupContentSemantics.Omission.Reason
            switch row.reason {
            case .hidden: reason = .hidden
            case .inbox: reason = .inbox
            case .unreadable: reason = .unreadable
            case .unsupportedType: reason = .unsupportedType
            case .unsafeLink: reason = .unsafeLink
            }
            return try BackupContentSemantics.Omission(root: XCTUnwrap(labels[row.root]),
                path: .init(rawValue: row.path), reason: reason, byteCount: row.byteCount)
        }
        let artifact = try contentArtifact(hash, kind: "backup-manifest", count: UInt64(bytes.count))
        return try (receipt(manifest: artifact),
                    readback(artifact: artifact, roots: tree.roots.map { try XCTUnwrap(labels[$0]) }, entries: entries, omissions: omissions))
    }
}

private struct ScopedContentFixture: Sendable {
    let root: URL
    let documents: URL
    let library: URL
    let group: URL
    let staging: URL

    init() throws {
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let physical = parent.hasPrefix("/var/") ? "/private" + parent : parent
        root = URL(fileURLWithPath: physical).appendingPathComponent("BSTBAK0012-" + UUID().uuidString)
        documents = root.appendingPathComponent("Documents")
        library = root.appendingPathComponent("Library")
        group = root.appendingPathComponent("OwnerGroup")
        staging = root.appendingPathComponent("Staging")
        for item in [documents, library, group, staging] {
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private func digest(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
    try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
}

private func contentArtifact(_ digest: ByStoreDomain.SHA256Digest, kind: String, count: UInt64) throws -> ArtifactRef {
    try .init(id: .init(digest: .init(digest: digest), kind: .init(kind)), byteCount: count, storageReferenceID: UUID())
}

private final class ContentFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
    func expire() { lock.withLock { value = 20 } }
}

private struct ContentFixtureError: Error, CustomStringConvertible {
    var description: String { "private-sentinel" }
}
