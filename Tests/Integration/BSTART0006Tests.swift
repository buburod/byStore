import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

#if os(macOS)
@MainActor
final class BSTART0006Tests: XCTestCase {
    func testIndependentVerificationWithNestedCodeDoesNotClaimExternalTrust() throws {
        let fixture = try SignedVerificationFixture(nested: true)
        defer { fixture.remove() }
        let report = try fixture.report()
        XCTAssertTrue(report.satisfiesPolicy)
        XCTAssertTrue(report.isLocallyVerified)
        XCTAssertFalse(report.hasFailure)
        XCTAssertEqual(report.artifactID, fixture.artifact.id)
        XCTAssertEqual(report.manifestID, fixture.artifact.manifestID)
        XCTAssertEqual(report.findings.first { $0.dimension == .externalTrust }?.status, .unavailable)
        XCTAssertEqual(report.findings.first { $0.dimension == .deviceAcceptance }?.status, .unavailable)
        let required = VerificationDimension.mandatoryLocal.union([.externalTrust, .deviceAcceptance])
        let qualification = try fixture.report(policy: .init(revision: 1, requiredDimensions: required))
        XCTAssertTrue(qualification.isLocallyVerified)
        XCTAssertFalse(qualification.satisfiesPolicy)
        XCTAssertFalse(String(reflecting: report).contains("private-sentinel"))
    }

    func testEachExecutablePageIsBoundToCodeDirectory() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        for position in [1024, 6144] {
            var changed = fixture.executable
            changed[position] ^= 1
            try fixture.write(changed, at: "Demo")
            assertFailure(.codeDirectory, try fixture.report())
        }
    }

    func testResourceChangeExtraAndMissingResourceFailExactSeal() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        try fixture.write(Data([77]), at: "Art.png")
        assertFailure(.resources, try fixture.report())
        try fixture.write(fixture.resource, at: "Art.png")
        try fixture.write(Data([1, 2, 3]), at: "Extra")
        assertFailure(.resources, try fixture.report())
        try FileManager.default.removeItem(at: fixture.url("Extra"))
        try FileManager.default.removeItem(at: fixture.url("Art.png"))
        assertFailure(.resources, try fixture.report())
    }

    func testInfoPlistAndResourceSealHaveIndependentSpecialSlots() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        let modified = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": fixture.identifier, "CFBundleExecutable": "Demo", "Title": "private-sentinel change"
        ], format: .binary, options: 0)
        try fixture.write(modified, at: "Info.plist")
        assertFailure(.codeDirectory, try fixture.report())
        try fixture.write(fixture.info, at: "Info.plist")
        let sameResources = try PropertyListSerialization.propertyList(from: fixture.seal, format: nil)
        let alternateSerialization = try PropertyListSerialization.data(fromPropertyList: sameResources, format: .xml, options: 0)
        XCTAssertNotEqual(fixture.seal, alternateSerialization)
        try fixture.write(alternateSerialization, at: "_CodeSignature/CodeResources")
        assertFailure(.codeDirectory, try fixture.report())
    }

    func testXMLEntitlementsAndDEREntitlementsFailIndependently() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        for slot in [5, 7] {
            var altered = fixture.executable
            let range = try XCTUnwrap(fixture.blobs[slot])
            altered[range.upperBound - 1] ^= 1
            try fixture.write(altered, at: "Demo")
            let report = try fixture.report()
            assertFailure(.entitlements, report)
            assertFailure(.codeDirectory, report)
        }
    }

    func testRequirementFromSystemCompilerIsCheckedAgainstExactTarget() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        var altered = fixture.executable
        let range = try XCTUnwrap(fixture.blobs[2])
        let team = Data(fixture.team.utf8)
        let name = try XCTUnwrap(altered.range(of: team, in: range))
        altered[name.lowerBound] = 90
        try fixture.write(altered, at: "Demo")
        assertFailure(.requirements, try fixture.report())
    }

    func testCMSRejectsChangedContentSignatureAndUnexpectedSigner() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        var altered = fixture.executable
        let cms = try XCTUnwrap(fixture.blobs[0x10000])
        altered[cms.upperBound - 1] ^= 1
        try fixture.write(altered, at: "Demo")
        assertFailure(.cms, try fixture.report())

        try fixture.write(fixture.executable, at: "Demo")
        let otherCertificate = CertificateID(digest: try .init(bytes: Data(repeating: 19, count: 32)))
        assertFailure(.cms, try fixture.report(certificate: otherCertificate))
        var directoryChange = fixture.executable
        let directory = try XCTUnwrap(fixture.blobs[0])
        directoryChange[directory.upperBound - 1] ^= 1
        try fixture.write(directoryChange, at: "Demo")
        assertFailure(.cms, try fixture.report())
    }

    func testEmbeddedProfileMustMatchTheFrozenBytesAndCurrentSubject() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        var bytes = fixture.profile
        bytes[bytes.count - 1] ^= 1
        try fixture.write(bytes, at: "embedded.mobileprovision")
        assertFailure(.entitlements, try fixture.report())
        try fixture.write(fixture.profile, at: "embedded.mobileprovision")
        assertFailure(.entitlements, try fixture.report(profileUUID: UUID()))
    }

    func testVersionedFrameworkResourcesAndAliasesBindToTheSignedVersion() throws {
        let fixture = try SignedVerificationFixture(nested: true, versioned: true)
        defer { fixture.remove() }
        XCTAssertTrue(try fixture.report().satisfiesPolicy)
        let alias = fixture.url("Frameworks/Child.framework/Versions/Current")
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "Other")
        assertFailure(.resources, try fixture.report())
    }

    func testNestedResourceAndUnexpectedCodeAreBothChecked() throws {
        let fixture = try SignedVerificationFixture(nested: true)
        defer { fixture.remove() }
        try fixture.write(Data([1]), at: "Frameworks/Child.framework/Art.png")
        assertFailure(.resources, try fixture.report())
        try fixture.write(fixture.resource, at: "Frameworks/Child.framework/Art.png")
        try fixture.write(fixture.executable, at: "Frameworks/Extra.dylib")
        assertFailure(.resources, try fixture.report())
    }

    func testCancellationAndDeadlineNeverPublishPartialEvidence() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        for code in [FailureCode.cancelled, .deadlineExceeded] {
            var reads = 0
            let expected = Failure(classification: .init(domain: .artifact, code: code, phase: .verified,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
            XCTAssertThrowsError(try fixture.report(check: {
                reads += 1
                if reads == 12 { throw expected }
            })) { error in
                XCTAssertEqual((error as? Failure)?.code, code)
            }
        }
    }

    func testProtectedArchiveDeliveryRevalidatesCurrentOwnerAfterVerification() async throws {
        let signed = try SignedVerificationFixture()
        defer { signed.remove() }
        let storage = try ArtifactRepositoryFixture(teamScoped: true)
        defer { storage.cleanup() }
        let operation = storage.newOperation()
        let main = try XCTUnwrap(signed.manifest.targets.first)
        let (source, _) = try await storage.place(Data("original fixture bytes".utf8), operation: operation)
        let original = try BundleManifest(id: signed.manifest.id, artifactID: source.id, revision: 1,
            originalMainBundleID: signed.manifest.originalMainBundleID, targets: [main],
            platform: signed.manifest.platform, expandedByteCount: signed.manifest.expandedByteCount)
        let plan = try signed.signingPlan(storage: storage, operation: operation, source: source, manifest: original)
        let stage = try StageLease(id: UUID(), source: source, manifest: original, operation: operation, context: plan.context,
            deadline: storage.deadline, stageRevision: 1, issuedAt: storage.clock.now())
        let zip = try Archive(accessMode: .create)
        for relative in ["Art.png", "Demo", "Info.plist", "_CodeSignature/CodeResources", "embedded.mobileprovision"] {
            let bytes = try Data(contentsOf: signed.url(relative))
            try zip.addEntry(with: main.path.rawValue + "/" + relative, type: .file, uncompressedSize: Int64(bytes.count)) {
                position, length in bytes.subdata(in: Int(position)..<(Int(position) + length))
            }
        }
        let (artifact, file) = try await storage.place(XCTUnwrap(zip.data), operation: operation, manifest: signed.manifest.id)
        let input = try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: storage.scope,
                                      generations: storage.generations, deadline: storage.deadline, issuedAt: storage.clock.now())
        let access = try FileScope(rootID: storage.rootID, owner: .artifacts, operation: operation, scope: storage.scope,
            generations: storage.generations, allowedActions: [.read, .delete], deadline: storage.deadline)
        let read = try await storage.files.files(.read(file, leaseDeadline: storage.deadline), authorization: access)
        guard case .readLease(let fileLease) = read.outcome else { return XCTFail("Expected protected read access") }
        let privateStages = storage.root.appendingPathComponent("private-stages")
        try FileManager.default.createDirectory(at: privateStages, withIntermediateDirectories: false)
        let archives = ConfinedArchiveAdapter(files: storage.files, stageParent: privateStages, clock: storage.clock)
        let extracted = try await archives.extract(fileLease, for: input, authorization: access,
                                                    policy: ArchivePolicy(), linkBoundary: main.path)
        let target = try BundleTarget(path: main.path, kind: .application, originalBundleID: signed.manifest.originalMainBundleID,
                                      effectiveBundleID: .init(signed.identifier), entitlements: signed.entitlements)
        let policy = try VerificationPolicy(revision: 1)
        let verifier = IndependentSignatureVerifier(archives: archives, clock: storage.clock, current: { _ in plan.context })
        let positive = try await verifier.verify(input, extracted: extracted, authorization: access, stage: stage,
            manifest: original, plan: plan, approvedTargets: [target], policy: policy)
        XCTAssertTrue(positive.satisfiesPolicy)
        XCTAssertEqual(positive.artifactID, artifact.id)
        let changed = try FrozenContext(operationID: operation.operationID, scope: storage.scope, configurationRevision: .init(rawValue: 2),
            generations: storage.generations, deadline: plan.context.deadline,
            interactionPolicy: .foreground, planDigests: plan.context.planDigests)
        let scripted = ScriptedVerificationContext(first: plan.context, last: changed)
        let staleVerifier = IndependentSignatureVerifier(archives: archives, clock: storage.clock,
            current: { _ in await scripted.read() })
        do {
            _ = try await staleVerifier.verify(input, extracted: extracted, authorization: access, stage: stage,
                manifest: original, plan: plan, approvedTargets: [target], policy: policy)
            XCTFail("Expected the late scope check to prevent delivery")
        } catch let error as Failure {
            XCTAssertEqual(error.code, .staleGeneration)
            XCTAssertFalse(String(describing: error).contains("private-sentinel"))
        }
        let observed = await scripted.readCount
        XCTAssertEqual(observed, 2)
        try await archives.release(extracted, authorization: access)
    }

    private func assertFailure(_ expected: VerificationDimension, _ report: VerificationReport,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(report.findings.first { $0.dimension == expected }?.status, .failed, file: file, line: line)
        XCTAssertFalse(report.satisfiesPolicy, file: file, line: line)
        XCTAssertFalse(report.isLocallyVerified, file: file, line: line)
    }
}

struct SignedVerificationFixture {
    let team = "FIXTUREM08"
    let identifier = "org.example.private-sentinel"
    let root: URL
    let bundle: URL
    let profileUUID = UUID()
    let artifact: ArtifactRef
    let certificate: CertificateID
    let manifest: BundleManifest
    let entitlements: ProvisioningEntitlements
    let profile: Data
    let info: Data
    let seal: Data
    let executable: Data
    let blobs: [Int: Range<Int>]
    let resource = Data("private-sentinel resource".utf8)

    init(nested: Bool = false, versioned: Bool = false) throws {
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let base = URL(fileURLWithPath: configured ?? FileManager.default.temporaryDirectory.path).resolvingSymlinksInPath()
        root = base.appendingPathComponent("local-signed-verification-" + UUID().uuidString)
        let tree = root.appendingPathComponent("candidate")
        let app = "Payload/Demo.app"
        bundle = tree.appendingPathComponent(app)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("_CodeSignature"), withIntermediateDirectories: true)
            let signer = try FixtureCMS(root: root, team: team)
            let cert = try Data(contentsOf: root.appendingPathComponent("fixture-certificate.der"))
            certificate = .init(digest: try fixtureDigest(cert))
            let profilePlist = try PropertyListSerialization.data(fromPropertyList: [
                "UUID": profileUUID.uuidString, "TeamIdentifier": [team], "DeveloperCertificates": [cert]
            ], format: .binary, options: 0)
            profile = try signer.sign(profilePlist, detached: false)
            try profile.write(to: bundle.appendingPathComponent("embedded.mobileprovision"))
            let entitlement = try ProvisioningEntitlement(key: "get-task-allow", value: .boolean(true))
            entitlements = try .init(entries: [entitlement])
            var files = ["Art.png": ["hash2": Data(SHA256.hash(data: resource))]]
            var additional: [ManifestTarget] = []
            let plist = try Self.info(identifier: identifier, executable: "Demo")
            info = plist
            if nested {
                let folder = "Frameworks/Child.framework"
                let childRoot = bundle.appendingPathComponent(folder)
                let version = versioned ? "/Versions/A" : ""
                let signingRoot = bundle.appendingPathComponent(folder + version)
                let infoPath = versioned ? "Resources/Info.plist" : "Info.plist"
                try FileManager.default.createDirectory(at: signingRoot.appendingPathComponent("_CodeSignature"), withIntermediateDirectories: true)
                if versioned {
                    try FileManager.default.createDirectory(at: signingRoot.appendingPathComponent("Resources"), withIntermediateDirectories: true)
                    for (name, destination) in [("Versions/Current", "A"), ("Child", "Versions/Current/Child"),
                                                ("Resources", "Versions/Current/Resources")] {
                        try FileManager.default.createSymbolicLink(atPath: childRoot.appendingPathComponent(name).path,
                                                                  withDestinationPath: destination)
                    }
                }
                let childID = identifier + ".child"
                let childInfo = try Self.info(identifier: childID, executable: "Child")
                let childSeal = try Self.seal(files)
                let child = try signer.executable(identifier: childID, info: childInfo, seal: childSeal, withEntitlements: false, fileType: 6)
                for (relative, bytes) in [(infoPath, childInfo), ("_CodeSignature/CodeResources", childSeal),
                                          ("Child", child.bytes), ("Art.png", resource)] {
                    try bytes.write(to: signingRoot.appendingPathComponent(relative))
                }
                files[folder] = ["cdhash": child.cdhash]
                additional.append(try ManifestTarget(path: .init(rawValue: app + "/" + folder), kind: .nestedCode,
                    parentPath: .init(rawValue: app), originalBundleID: .init(childID),
                    executablePath: .init(rawValue: app + "/" + folder + version + "/Child"), executableDigest: fixtureDigest(child.bytes),
                    infoPlistDigest: fixtureDigest(childInfo), byteCount: UInt64(child.bytes.count)))
            }
            seal = try Self.seal(files)
            let candidate = try signer.executable(identifier: identifier, info: plist, seal: seal, withEntitlements: true)
            executable = candidate.bytes
            blobs = candidate.ranges
            for (relative, bytes) in [("Info.plist", plist), ("_CodeSignature/CodeResources", seal),
                                      ("Demo", executable), ("Art.png", resource)] {
                try bytes.write(to: bundle.appendingPathComponent(relative))
            }
            let main = try ManifestTarget(path: .init(rawValue: app), kind: .mainApplication,
                originalBundleID: .init(identifier), executablePath: .init(rawValue: app + "/Demo"),
                executableDigest: fixtureDigest(executable), infoPlistDigest: fixtureDigest(plist), byteCount: UInt64(executable.count))
            let manifestID = ManifestID(digest: try fixtureDigest(plist))
            artifact = try ArtifactRef(id: .init(digest: .init(digest: fixtureDigest(executable)), kind: .init("ipa")),
                byteCount: UInt64(executable.count), manifestID: manifestID, storageReferenceID: UUID())
            manifest = try BundleManifest(id: manifestID, artifactID: artifact.id, revision: 1, originalMainBundleID: .init(identifier),
                targets: [main] + additional, platform: .init("ios"),
                expandedByteCount: UInt64(executable.count) + additional.reduce(0) { $0 + $1.byteCount })
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func url(_ path: String) -> URL { bundle.appendingPathComponent(path) }
    func write(_ data: Data, at path: String) throws { try data.write(to: url(path)) }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func report(policy: VerificationPolicy? = nil, certificate: CertificateID? = nil,
                profileUUID: UUID? = nil, check: () throws -> Void = {}) throws -> VerificationReport {
        let approvals = [manifest.targets.first { $0.kind == .mainApplication }!.path:
            SignedBundleExpectations.Approval(identifier: identifier, entitlements: entitlements,
                profileDigest: .init(digest: try fixtureDigest(profile)), profileUUID: profileUUID ?? self.profileUUID)]
        let audit = SignedBundleExpectations(manifest: manifest, approvals: approvals,
                                            certificate: certificate ?? self.certificate, team: team)
        return try audit.verify(at: root.appendingPathComponent("candidate"), candidate: artifact,
                                policy: policy ?? .init(revision: 1), check: check)
    }

    func signingPlan(storage: ArtifactRepositoryFixture, operation: OperationIdentity, source: ArtifactRef,
                     manifest: BundleManifest) throws -> SigningPlan {
        let scope = try XCTUnwrap(storage.team)
        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: try XCTUnwrap(scope.teamID))
        let identifier = EffectiveBundleID(self.identifier)
        let profileID = ProfileID(digest: try fixtureDigest(profile))
        let now = Date()
        let grant = try ProvisioningProfile(profileID: profileID, profileUUID: profileUUID, accountTeam: team,
            bundlePattern: .exact(identifier), createdAt: now, expiresAt: now.addingTimeInterval(600),
            certificateIDs: [certificate], deviceIdentifiers: [], appGroups: [], capabilities: [], entitlements: entitlements,
            signatureTrust: .unverified)
        let profilePlan = ProfilePlanDigest(digest: try fixtureDigest(info))
        let effectID = EffectID(rawValue: UUID())
        let subjects: [EvidenceSubjectID] = [.team(team), .profile(profileID)]
        let intent = OperationEffectIntent(operationID: operation.operationID, effectID: effectID,
            attemptID: operation.attemptID, planVersion: .init(revision: 1, digest: profilePlan.digest),
            kind: .profileMutation, scope: storage.scope, generations: storage.generations, subjectIDs: subjects,
            desiredDigest: profileID.digest, priorDigest: nil, deadline: storage.deadline, requiresObservation: true)
        let effect = EffectReceipt(operationID: operation.operationID, effectID: effectID,
            scope: storage.scope, generations: storage.generations, subjectIDs: subjects, recordedAt: now,
            certainty: .confirmed, evidence: .init(level: .serviceAcknowledged, actualDigest: profileID.digest))
        let proof = Observation(id: .init(rawValue: UUID()), operationID: operation.operationID,
            effectID: effectID, scope: storage.scope, generations: storage.generations, subjectIDs: subjects,
            observedAt: now, evidence: .init(level: .independentlyObserved, actualDigest: profileID.digest))
        let receipt = try ProvisioningReceipt(operation: operation, scope: scope, outcome: .confirmed,
            certainty: .confirmed, recovery: .none, intents: [intent], effects: [effect], observations: [proof])
        let profiles = try ProfileSet(scope: scope, operation: operation, planRevision: profilePlan, revision: 1,
            assignments: [.init(targetPath: manifest.targets[0].path, profile: grant)], receipt: receipt)
        let identity = try IdentitySelection(identityID: .init(UUID()), signingKey: SigningIdentityKey(
            certificateID: certificate, keyID: .init(UUID()), publicKeyFingerprint: .init(digest: fixtureDigest(profile)),
            accountTeam: team), keyOwner: .team(team),
            keyGenerations: .init(account: scope.generations.account, team: scope.generations.team),
            policy: .init(use: .appleService, requiresTrustedIssuer: false,
                          requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let digest = ArtifactPlanDigest(digest: try fixtureDigest(executable))
        let context = try FrozenContext(operationID: operation.operationID, scope: storage.scope, configurationRevision: .init(rawValue: 1),
            generations: storage.generations, deadline: .init(instant: now.addingTimeInterval(600)),
            interactionPolicy: .foreground, planDigests: .init(artifact: digest, profile: profilePlan))
        return try SigningPlan(operation: operation, context: context, originalArtifact: source, manifest: manifest,
            artifactPlanDigest: digest, profileSet: profiles, identitySelection: identity, enginePolicyRevision: 1)
    }

    private static func info(identifier: String, executable: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": executable, "CFBundlePackageType": "APPL"
        ], format: .binary, options: 0)
    }

    private static func seal(_ files: [String: [String: Data]]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["files2": files], format: .binary, options: 0)
    }
}

private actor ScriptedVerificationContext {
    let first: FrozenContext
    let last: FrozenContext
    private(set) var readCount = 0

    init(first: FrozenContext, last: FrozenContext) {
        self.first = first
        self.last = last
    }

    func read() -> FrozenContext {
        readCount += 1
        return readCount == 1 ? first : last
    }
}

struct FixtureCMS: Sendable {
    let root: URL
    let team: String

    init(root: URL, team: String) throws {
        self.root = root
        self.team = team
        try run("/usr/bin/openssl", ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256",
            "-days", "1", "-subj", "/CN=byStore Test Verification/OU=" + team,
            "-keyout", "fixture-key.pem", "-out", "fixture-certificate.pem"])
        try run("/usr/bin/openssl", ["x509", "-in", "fixture-certificate.pem", "-outform", "DER", "-out", "fixture-certificate.der"])
    }

    init(existing root: URL, team: String) {
        self.root = root
        self.team = team
    }

    func sign(_ bytes: Data, detached: Bool) throws -> Data {
        try bytes.write(to: root.appendingPathComponent("cms-input"))
        var args = ["cms", "-sign", "-in", "cms-input", "-binary", "-outform", "DER", "-md", "sha256", "-nosmimecap",
                    "-signer", "fixture-certificate.pem", "-inkey", "fixture-key.pem", "-out", "cms-output"]
        if !detached { args.append("-nodetach") }
        try run("/usr/bin/openssl", args)
        return try Data(contentsOf: root.appendingPathComponent("cms-output"))
    }

    /// The fixture uses an inert Mach-O layout vector. The native requirement compiler
    /// and OpenSSL CLI generate independent blobs for the verifier to consume.
    func executable(identifier: String, info: Data, seal: Data, withEntitlements: Bool, fileType: UInt32 = 2, preparedPages: Data? = nil)
        throws -> (bytes: Data, ranges: [Int: Range<Int>], cdhash: Data) {
        let requirementText = "identifier \"" + identifier + "\" and anchor apple generic and certificate leaf[subject.OU] = \"" + team + "\""
        try run("/usr/bin/csreq", ["-r", "=" + requirementText, "-b", "requirement.bin"])
        let compiled = try Data(contentsOf: root.appendingPathComponent("requirement.bin"))
        let requirement = be(0xfade0c01) + be(UInt32(20 + compiled.count)) + be(1) + be(3) + be(20) + compiled
        var signedParts = [1: info, 2: requirement, 3: seal]
        var embedded = [2: requirement]
        if withEntitlements {
            let xml = try PropertyListSerialization.data(fromPropertyList: ["get-task-allow": true], format: .xml, options: 0)
            let der = Data([0x70, 0x1a, 0x02, 0x01, 0x01, 0xb0, 0x15, 0x30, 0x13, 0x0c, 0x0e])
                + Data("get-task-allow".utf8) + Data([0x01, 0x01, 0xff])
            signedParts[5] = blob(0xfade7171, xml)
            signedParts[7] = blob(0xfade7172, der)
            embedded[5] = signedParts[5]
            embedded[7] = signedParts[7]
        }
        let codeLength = 8_192
        let reservation = 4_096
        let words: [UInt32] = [0xfeedfacf, 0x0100000c, 0, fileType, 3, 160, 0, 0]
        var pages = words.reduce(into: Data()) { $0.append(le($1)) }
        pages.append(segment("__TEXT", offset: 0, size: UInt32(codeLength), protection: 5))
        pages.append(segment("__LINKEDIT", offset: UInt32(codeLength), size: UInt32(reservation), protection: 1))
        pages.append(le(0x1d) + le(16) + le(UInt32(codeLength)) + le(UInt32(reservation)))
        pages.append(Data(repeating: 11, count: codeLength - pages.count))
        if let preparedPages {
            guard preparedPages.count == codeLength else { throw CocoaError(.fileReadCorruptFile) }
            pages = preparedPages
        }
        let identifierBytes = Data(identifier.utf8) + Data([0])
        let teamBytes = Data(team.utf8) + Data([0])
        let special = (1...7).reversed().reduce(into: Data()) { data, slot in
            data.append(signedParts[slot].map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32))
        }
        let hashOffset = 88 + identifierBytes.count + teamBytes.count + special.count
        var directory = be(0xfade0c02) + be(UInt32(hashOffset + 64)) + be(0x20400) + be(0)
        directory.append(be(UInt32(hashOffset)) + be(88) + be(7) + be(2) + be(UInt32(codeLength)))
        directory.append(Data([32, 2, 0, 12]) + be(0) + be(0) + be(UInt32(88 + identifierBytes.count)) + Data(count: 36))
        XCTAssertEqual(directory.count, 88)
        directory.append(identifierBytes + teamBytes + special)
        directory.append(Data(SHA256.hash(data: pages.prefix(4_096))))
        directory.append(Data(SHA256.hash(data: pages.suffix(4_096))))
        embedded[0] = directory
        embedded[0x10000] = try blob(0xfade0b01, sign(directory, detached: true))
        let indices = embedded.keys.sorted()
        var payload = Data()
        var index = Data()
        var ranges: [Int: Range<Int>] = [:]
        for slot in indices {
            let data = try XCTUnwrap(embedded[slot])
            let offset = 12 + indices.count * 8 + payload.count
            let absolute = codeLength + offset
            index.append(be(UInt32(slot)) + be(UInt32(offset)))
            ranges[slot] = absolute..<(absolute + data.count)
            payload.append(data)
        }
        let length = 12 + index.count + payload.count
        guard length <= reservation else { throw CocoaError(.fileWriteOutOfSpace) }
        return (pages + be(0xfade0cc0) + be(UInt32(length)) + be(UInt32(indices.count))
                + index + payload + Data(count: reservation - length), ranges,
                Data(SHA256.hash(data: directory).prefix(20)))
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func segment(_ name: String, offset: UInt32, size: UInt32, protection: UInt32) -> Data {
        let nameBytes = Data(name.utf8)
        var data = le(0x19) + le(72)
        data.append(nameBytes)
        data.append(Data(count: 16 - nameBytes.count))
        let fields: [UInt32] = [offset, 1, size, 0, offset, 0, size, 0, protection, protection, 0, 0]
        for field in fields { data.append(le(field)) }
        return data
    }

    private func le(_ word: UInt32) -> Data {
        var encoded = word.littleEndian
        return withUnsafeBytes(of: &encoded) { Data($0) }
    }

    private func be(_ word: UInt32) -> Data {
        var big = word.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    private func blob(_ magic: UInt32, _ payload: Data) -> Data {
        be(magic) + be(UInt32(payload.count + 8)) + payload
    }
}

private func fixtureDigest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
    try .init(bytes: Data(SHA256.hash(data: data)))
}
#endif
