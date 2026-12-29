import ByStoreDomain
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTIDN0014Tests: XCTestCase {
    #if os(macOS)
    func testExactIndependentRunningSignatureRemainsDiagnostic() async throws {
        let signed = try SignedVerificationFixture()
        defer { signed.remove() }
        let profileID = try ProfileID(digest: ByStoreDomain.SHA256Digest(bytes: Data(CryptoKit.SHA256.hash(data: signed.profile))))
        let f = try DiagnosticFixture(artifact: signed.artifact, bundle: signed.identifier, team: signed.team,
                                      certificate: signed.certificate, profileID: profileID, profileUUID: signed.profileUUID)
        let actual = try signed.report()
        let observation = try f.observation(verification: actual)
        let report = try await f.workflow(observation).inspect(f.binding)
        XCTAssertEqual(report.finding, .matchesLocally)
        XCTAssertEqual(report.certificateStatus, .unknown)
        XCTAssertEqual(report.guidance, .retryStatus)
        XCTAssertEqual(actual.findings.first { $0.dimension == .externalTrust }?.status, .unavailable)
        XCTAssertFalse(String(reflecting: report).contains("private-sentinel"))
    }
    #endif

    func testMissingProfileAndMissingLeafStayDistinct() async throws {
        let f = try DiagnosticFixture()
        for (request, expected) in [(try f.observation(missingProfile: true), Diagnostic.Finding.missingProfile),
                                    (try f.observation(missingLeaf: true), .missingCertificate)] {
            let report = try await f.workflow(request).inspect(f.binding)
            XCTAssertEqual(report.finding, expected)
        }
    }

    func testExpiredProfileAndCertificateStayDistinct() async throws {
        let f = try DiagnosticFixture()
        let profile = try f.profile(ends: f.instant)
        let leaf = try f.leaf(expires: f.instant)
        for (request, expected) in [(try f.observation(profile: profile), Diagnostic.Finding.expiredProfile),
                                    (try f.observation(leaf: leaf), .expiredCertificate)] {
            let report = try await f.workflow(request).inspect(f.binding)
            XCTAssertEqual(report.finding, expected)
        }
    }

    func testDifferentAccountAndTeamUseTheBoundProfileRatherThanSubjectClaims() async throws {
        let f = try DiagnosticFixture()
        let otherAccount = AccountTeamKey(accountID: AccountID(DiagnosticFixture.id(21)), appleTeamID: f.team.appleTeamID)
        let otherTeam = AccountTeamKey(accountID: f.team.accountID, appleTeamID: AppleTeamID("OTHERTEAM1"))
        for (team, finding) in [(otherAccount, Diagnostic.Finding.differentAccount), (otherTeam, .differentTeam)] {
            let profile = try f.profile(team: team)
            let report = try await f.workflow(f.observation(profile: profile)).inspect(f.binding)
            XCTAssertEqual(report.finding, finding)
            XCTAssertEqual(report.certificateStatus, .unknown)
        }
    }

    func testExternalAndProbableKeyLossProvideGuidanceWithoutTrust() async throws {
        let f = try DiagnosticFixture()
        let other = try CertificateID(digest: DiagnosticFixture.digest(40))
        let profile = try f.profile(certificate: other)
        for (name, reason) in [("SideStore private-sentinel", Diagnostic.Finding.probableKeyLoss),
                              ("AltStore private-sentinel", .probableKeyLoss), ("External private-sentinel", .externalSigner)] {
            let leaf = try f.leaf(certificate: other, name: name)
            let report = try await f.workflow(f.observation(profile: profile, leaf: leaf)).inspect(f.binding)
            XCTAssertEqual(report.finding, reason)
            XCTAssertEqual(report.guidance, .reviewSigningIdentity)
            XCTAssertEqual(report.certificateStatus, .unknown)
            XCTAssertFalse(String(reflecting: report).contains("private-sentinel"))
        }
        let claim = try f.verification(level: .claim)
        let leaf = try f.leaf(certificate: other, name: "SideStore private-sentinel")
        let unverified = try await f.workflow(f.observation(profile: profile, leaf: leaf, verification: claim)).inspect(f.binding)
        XCTAssertEqual(unverified.finding, .verificationUnavailable)
    }

    func testFreeTeamAbsenceAndVerifiedRevocationStayDistinct() async throws {
        let f = try DiagnosticFixture()
        let portal = Diagnostic.PortalVisibility(team: f.team, certificate: f.certificate, program: .free, membership: .absent)
        let missing = try await f.workflow(f.observation(portal: portal)).inspect(f.binding)
        XCTAssertEqual(missing.finding, .freeTeamCertificateAbsent)
        XCTAssertEqual(missing.certificateStatus, .unknown)
        let paid = Diagnostic.PortalVisibility(team: f.team, certificate: f.certificate, program: .paid, membership: .absent)
        let unlisted = try await f.workflow(f.observation(portal: paid)).inspect(f.binding)
        XCTAssertEqual(unlisted.finding, .certificateAbsent)
        let revoked = try f.status(.revoked, observed: -1, validUntil: 100)
        let status = try await f.workflow(f.observation(portal: portal, status: revoked)).inspect(f.binding)
        XCTAssertEqual(status.finding, .revoked)
        XCTAssertEqual(status.certificateStatus, .revoked)
    }

    func testExactGoodFreshnessAndUnavailableStatusStayDistinct() async throws {
        let f = try DiagnosticFixture()
        let valid = try f.status(.good, observed: -30, validUntil: 1)
        let tooOld = try f.status(.good, observed: -31, validUntil: 1)
        let expired = try f.status(.good, observed: -1, validUntil: 0)
        let future = try f.status(.good, observed: 1, validUntil: 5)
        let unavailable = try CertificateStatusEvidence(identity: f.binding.selectedIdentity, certificateID: f.certificate,
            status: .unavailable, evidenceLevel: nil, observedAt: nil, platformValidUntil: nil, nextAction: .retryWhenAvailable)
        for (evidence, expected) in [(valid, CertificateRevocationStatus.good), (tooOld, .unknown),
                                     (expired, .unknown), (future, .unknown), (unavailable, .unavailable)] {
            let report = try await f.workflow(f.observation(status: evidence)).inspect(f.binding)
            XCTAssertEqual(report.certificateStatus, expected)
            XCTAssertEqual(report.finding, .matchesLocally)
        }
    }

    func testMissingLockedAndMismatchedKeysDoNotMatch() async throws {
        let f = try DiagnosticFixture()
        let running = try f.observation()
        for (key, correspondence, finding) in [(IdentityKeyAvailability.missing, IdentityKeyCorrespondence.unknown,
                                                Diagnostic.Finding.keyMissing), (.locked, .unknown, .keyUnavailable),
                                               (.available, .mismatch, .keyMismatch)] {
            let identity = try f.identity(key: key, correspondence: correspondence)
            let report = try await f.workflow(running, identity: identity).inspect(f.binding)
            XCTAssertEqual(report.finding, finding)
        }
    }

    func testFailedVerificationAndUnverifiedProfileDoNotMatch() async throws {
        let f = try DiagnosticFixture()
        let changed = try f.verification(failed: true)
        let mismatch = try await f.workflow(f.observation(verification: changed)).inspect(f.binding)
        XCTAssertEqual(mismatch.finding, .verificationFailed)
        let unverified = try f.profile(trust: .unverified)
        let unavailable = try await f.workflow(f.observation(profile: unverified)).inspect(f.binding)
        XCTAssertEqual(unavailable.finding, .verificationUnavailable)
    }

    func testForeignVerificationOwnerAndCertificateStatusAreRejected() async throws {
        let f = try DiagnosticFixture()
        let other = try DiagnosticFixture(artifact: ArtifactRef(id: .init(digest: .init(digest: DiagnosticFixture.digest(31)),
            kind: .init("ipa")), byteCount: 19, storageReferenceID: DiagnosticFixture.id(3)))
        let foreign = try f.observation(verification: other.verification())
        await expect(.staleGeneration) { _ = try await f.workflow(foreign).inspect(f.binding) }
        let wrongRevision = try f.identity(revision: 2)
        let observation = try f.observation()
        await expect(.staleGeneration) { _ = try await f.workflow(observation, identity: wrongRevision).inspect(f.binding) }
        let otherLeaf = try CertificateID(digest: DiagnosticFixture.digest(72))
        let wrongStatus = try f.status(.good, observed: -1, validUntil: 8, certificate: otherLeaf)
        let mismatch = try f.observation(status: wrongStatus)
        await expect(.staleGeneration) { _ = try await f.workflow(mismatch).inspect(f.binding) }
        let actualOtherLeaf = try f.leaf(certificate: otherLeaf)
        let actualOtherProfile = try f.profile(certificate: otherLeaf)
        let substituted = try f.observation(profile: actualOtherProfile, leaf: actualOtherLeaf, status: wrongStatus)
        await expect(.staleGeneration) { _ = try await f.workflow(substituted).inspect(f.binding) }
    }

    func testCancelExpiredAndUnavailableReadsKeepTypedRedactedFailure() async throws {
        let f = try DiagnosticFixture()
        let observation = try f.observation()
        let cannotRead = try f.workflow(observation, read: { _ in throw PrivateDiagnosticFixtureError() })
        await expect(.unavailable) { _ = try await cannotRead.inspect(f.binding) }
        let cancelled = try f.workflow(observation, read: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return observation
        })
        await Task { await expect(.cancelled) { _ = try await cancelled.inspect(f.binding) } }.value
        f.clock.expire()
        let noCallback = try f.workflow(observation, read: { _ in throw PrivateDiagnosticFixtureError() })
        await expect(.deadlineExceeded) { _ = try await noCallback.inspect(f.binding) }
    }

    func testChangedRunningArtifactDuringObservationPreventsPublication() async throws {
        let f = try DiagnosticFixture()
        let changed = try f.changedArtifact()
        let current = DiagnosticCurrent(f.binding)
        let observation = try f.observation()
        let workflow = try f.workflow(observation, current: { _ in await current.binding },
            read: { _ in await current.replace(changed); return observation })
        await expect(.staleGeneration) { _ = try await workflow.inspect(f.binding) }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("Expected typed diagnostic failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: problem).contains("private-sentinel"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type.", file: file, line: line)
        }
    }
}

private typealias Diagnostic = RunningSignatureDiagnostics

private struct DiagnosticFixture: Sendable {
    let clock = DiagnosticClock()
    let instant = Date(timeIntervalSince1970: 1_800_000_000)
    let artifact: ArtifactRef
    let binding: Diagnostic.Binding
    let team: AccountTeamKey
    let certificate: CertificateID
    let profileID: ProfileID
    let profileUUID: UUID

    init(artifact: ArtifactRef? = nil, bundle: String = "org.example.private-sentinel", team: String = "TEAMTRACE1",
         certificate: CertificateID? = nil, profileID: ProfileID? = nil, profileUUID: UUID = DiagnosticFixture.id(4)) throws {
        let accountID = AccountID(Self.id(9))
        let teamID = AppleTeamID(team)
        self.team = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let scope = try Scope(installationID: InstallationID(Self.id(1)), accountID: accountID, teamID: teamID)
        let generations = ContextGenerations(account: .init(rawValue: 3), team: .init(rawValue: 5))
        let operation = OperationIdentity(operationID: .init(Self.id(6)), attemptID: .init(Self.id(7)), requestID: .init(Self.id(8)))
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 4), generations: generations,
            deadline: .init(instant: instant.addingTimeInterval(60)), interactionPolicy: .foreground)
        let identity = try IdentityReference(identityID: .init(rawValue: Self.id(11)), scope: scope, generations: generations,
            inventoryRevision: .init(rawValue: 1), identityRevision: .init(rawValue: 1))
        let subject = try artifact ?? ArtifactRef(id: .init(digest: .init(digest: Self.digest(10)), kind: .init("ipa")),
            byteCount: 10, manifestID: .init(digest: Self.digest(11)), storageReferenceID: Self.id(10))
        self.artifact = subject
        binding = .init(operation: operation, context: context, deadline: .init(instant: .init(uptimeNanoseconds: 50)),
            runningArtifact: subject.id, runningBundle: EffectiveBundleID(bundle), selectedIdentity: identity,
            verificationPolicyRevision: 1)
        self.certificate = try certificate ?? CertificateID(digest: Self.digest(12))
        self.profileID = try profileID ?? ProfileID(digest: Self.digest(13))
        self.profileUUID = profileUUID
    }

    func workflow(_ observation: Diagnostic.RunningObservation, identity: IdentityReport? = nil,
                  current: Diagnostic.Current? = nil, read: Diagnostic.ReadRunning? = nil) throws -> Diagnostic {
        let identity = try identity ?? self.identity()
        return try Diagnostic(policy: .init(use: .appleService, requiresTrustedIssuer: true,
            requiresPositiveRevocationEvidence: true, maximumRevocationEvidenceAgeSeconds: 30),
            clock: clock, now: { instant }, current: current ?? { _ in binding },
            readRunning: read ?? { _ in observation }, readIdentity: { _ in identity })
    }

    func observation(profile: ProvisioningProfile? = nil, leaf: CertificateMetadata? = nil,
                     verification: VerificationReport? = nil, portal: Diagnostic.PortalVisibility? = nil,
                     status: CertificateStatusEvidence? = nil, missingProfile: Bool = false,
                     missingLeaf: Bool = false) throws -> Diagnostic.RunningObservation {
        try .init(binding: binding, profile: missingProfile ? nil : profile ?? self.profile(),
            leaf: missingLeaf ? nil : leaf ?? self.leaf(), verification: verification ?? self.verification(),
            portal: portal, status: status)
    }

    func profile(team: AccountTeamKey? = nil, certificate: CertificateID? = nil, ends: Date? = nil,
                 trust: ProfileSignatureTrust = .cryptographicallyVerified) throws -> ProvisioningProfile {
        try .init(profileID: profileID, profileUUID: profileUUID, accountTeam: team ?? self.team,
            bundlePattern: .exact(binding.runningBundle), createdAt: instant.addingTimeInterval(-100),
            expiresAt: ends ?? instant.addingTimeInterval(100), certificateIDs: [certificate ?? self.certificate],
            deviceIdentifiers: [], appGroups: [], capabilities: [], entitlements: .init(entries: []),
            signatureTrust: trust, trustEvidence: trust == .cryptographicallyVerified
                ? .init(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: instant) : nil)
    }

    func leaf(certificate: CertificateID? = nil, expires: Date? = nil,
              name: String = "private-sentinel leaf") throws -> CertificateMetadata {
        try .init(certificateID: certificate ?? self.certificate, publicKeyFingerprint: .init(digest: Self.digest(14)),
            subject: .init(rawValue: name), issuer: nil, teamClaim: nil, remoteCertificateID: nil,
            validity: .init(notBefore: instant.addingTimeInterval(-100), notAfter: expires ?? instant.addingTimeInterval(100)),
            issuerTrust: .trusted, revocation: .init(status: .unknown, evidenceLevel: nil, observedAt: nil))
    }

    func verification(level: EvidenceLevel = .cryptographicallyVerified, failed: Bool = false) throws -> VerificationReport {
        try .init(artifact: artifact, policy: .init(revision: 1),
            findings: VerificationDimension.mandatoryLocal.map { dimension in
                let fails = failed && dimension == .cms
                return try .init(dimension: dimension, status: fails ? .failed : .passed,
                                 evidence: fails ? nil : .init(level: level), failureCode: fails ? .invalidInput : nil)
            })
    }

    func identity(key: IdentityKeyAvailability = .available, correspondence: IdentityKeyCorrespondence = .verified,
                  revision: UInt64 = 1) throws -> IdentityReport {
        let row = binding.selectedIdentity
        let leaf = try leaf()
        return try .init(identityID: row.identityID, signingKey: .init(certificateID: certificate, keyID: .init(rawValue: Self.id(13)),
            publicKeyFingerprint: leaf.publicKeyFingerprint, accountTeam: team), keyOwner: .team(team),
            scope: row.scope, generations: row.generations, revision: .init(rawValue: revision),
            lifecycleStatus: .active, keyAvailability: key, keyCorrespondence: correspondence, certificate: leaf,
            profileMembership: .init(status: .unknown, profileIDs: []), observedAt: instant)
    }

    func status(_ status: CertificateRevocationStatus, observed: TimeInterval, validUntil: TimeInterval,
                certificate: CertificateID? = nil) throws -> CertificateStatusEvidence {
        try .init(identity: binding.selectedIdentity, certificateID: certificate ?? self.certificate, status: status,
            evidenceLevel: .cryptographicallyVerified, observedAt: instant.addingTimeInterval(observed),
            platformValidUntil: instant.addingTimeInterval(validUntil), nextAction: status == .revoked ? .replaceCertificate : nil)
    }

    func changedArtifact() throws -> Diagnostic.Binding {
        let b = binding
        return try .init(operation: b.operation, context: b.context, deadline: b.deadline,
            runningArtifact: .init(digest: .init(digest: Self.digest(32)), kind: b.runningArtifact.kind),
            runningBundle: b.runningBundle, selectedIdentity: b.selectedIdentity,
            verificationPolicyRevision: b.verificationPolicyRevision)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0x40,0,0x80,0,0,0,0,0,0,value))
    }
    static func digest(_ value: UInt8) throws -> ByStoreDomain.SHA256Digest { try .init(bytes: Data(repeating: value, count: 32)) }
}

private struct PrivateDiagnosticFixtureError: Error, CustomStringConvertible {
    var description: String { "private-sentinel unavailable fixture" }
}

private actor DiagnosticCurrent {
    private(set) var binding: Diagnostic.Binding
    init(_ binding: Diagnostic.Binding) { self.binding = binding }
    func replace(_ binding: Diagnostic.Binding) { self.binding = binding }
}

private final class DiagnosticClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time = MonotonicInstant(uptimeNanoseconds: 1)
    func now() -> MonotonicInstant { lock.withLock { time } }
    func expire() { lock.withLock { time = .init(uptimeNanoseconds: 50) } }
}
