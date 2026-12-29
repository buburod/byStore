import ByStoreDomain
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTOPS0022Tests: XCTestCase {
    func testFreshStatusForExactCustomSignerAdmitsOnlyTheOriginalRefresh() async throws {
        let f = try RefreshFixture()
        let owner = RefreshIdentityPort(f)
        let evaluator = RefreshEvaluator(try f.status(.good))
        let workflow = f.workflow(owner: owner, evaluator: evaluator)
        let result = try await workflow.evaluate(f.request)
        guard case .ready(let admission) = result else { return XCTFail("Expected exact profile-refresh evidence.") }
        XCTAssertEqual(admission.request, f.request)
        XCTAssertEqual(admission.certificate.revocation.certificateID, f.report.certificate.certificateID)
        XCTAssertEqual(admission.certificate.revocation.status, .good)
        let readback = try await workflow.revalidate(admission, for: f.request)
        XCTAssertEqual(readback, result)
        let count = await evaluator.calls
        XCTAssertEqual(count, 1)
        XCTAssertFalse(String(reflecting: admission).contains("private-fixture"))
        let mutations = await owner.mutations
        XCTAssertEqual(mutations, 0)
    }

    func testRevocationUnknownAndOCSPOutageProduceDistinctBlockers() async throws {
        let f = try RefreshFixture()
        for (status, blocker) in [(CertificateRevocationStatus.revoked, RefreshGate.Blocker.certificateRevoked),
                                  (.unavailable, .certificateStatusUnavailable), (.unknown, .certificateStatusUnknown)] {
            let workflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: RefreshEvaluator(try f.status(status)))
            let result = try await workflow.evaluate(f.request)
            XCTAssertEqual(result, .blocked(blocker))
        }
    }

    func testStaleFutureAndExpiredPositiveEvidenceCannotAdmitRefresh() async throws {
        let f = try RefreshFixture()
        for evidence in [try f.status(.good, observed: -61, until: 300),
                         try f.status(.good, observed: 1, until: 300),
                         try f.status(.good, observed: -1, until: 0)] {
            let workflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: RefreshEvaluator(evidence))
            let result = try await workflow.evaluate(f.request)
            XCTAssertEqual(result, .blocked(.certificateStatusUnknown))
        }
    }

    func testExpiredAndNotYetValidCertificatesNeverRequestOCSP() async throws {
        let f = try RefreshFixture()
        let expired = try f.identityReport(validity: .init(notBefore: f.instant.addingTimeInterval(-100), notAfter: f.instant))
        let future = try f.identityReport(validity: .init(notBefore: f.instant.addingTimeInterval(1), notAfter: f.instant.addingTimeInterval(10)))
        for (report, reason) in [(expired, RefreshGate.Blocker.certificateExpired), (future, .certificateNotYetValid)] {
            let evaluator = RefreshEvaluator(try f.status(.good))
            let workflow = f.workflow(owner: RefreshIdentityPort(f, report: report), evaluator: evaluator)
            let result = try await workflow.evaluate(f.request)
            let count = await evaluator.calls
            XCTAssertEqual(result, .blocked(reason))
            XCTAssertEqual(count, 0)
        }
    }

    func testKeyLossLockedKeyAndMismatchedKeyBlockWithoutRequestingOCSP() async throws {
        let f = try RefreshFixture()
        for (key, correspondence, reason) in [
            (IdentityKeyAvailability.missing, IdentityKeyCorrespondence.unknown, RefreshGate.Blocker.keyMissing),
            (.locked, .unknown, .keyUnavailable), (.available, .mismatch, .keyMismatch)
        ] {
            let report = try f.identityReport(key: key, correspondence: correspondence)
            let evaluator = RefreshEvaluator(try f.status(.good))
            let result = try await f.workflow(owner: RefreshIdentityPort(f, report: report), evaluator: evaluator).evaluate(f.request)
            let count = await evaluator.calls
            XCTAssertEqual(result, .blocked(reason))
            XCTAssertEqual(count, 0)
        }
    }

    func testChangedOrUnboundSignerDoesNotSilentlyChooseAnotherIdentity() async throws {
        let f = try RefreshFixture()
        let evaluator = RefreshEvaluator(try f.status(.good))
        let replacement = try IdentityReference(identityID: .init(rawValue: RefreshFixture.id(71)), scope: f.reference.scope,
            generations: f.reference.generations, inventoryRevision: f.reference.inventoryRevision, identityRevision: f.reference.identityRevision)
        let changed = try await f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator).evaluate(f.requestReplacing(identity: replacement))
        XCTAssertEqual(changed, .blocked(.signerChanged))

        let missing = try RefreshFixture(withSigner: false)
        let absent = try await missing.workflow(owner: RefreshIdentityPort(missing), evaluator: evaluator).evaluate(missing.request)
        XCTAssertEqual(absent, .blocked(.signerUnknown))
        let count = await evaluator.calls
        XCTAssertEqual(count, 0)
    }

    func testSelectionChangesDuringOCSPDiscardTheResult() async throws {
        let f = try RefreshFixture()
        let live = RefreshSelection(f.request.selection)
        let other = try f.selection(revision: 2)
        let evaluator = RefreshEvaluator(try f.status(.good), action: { await live.replace(other) })
        let workflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator, current: { _ in await live.selection })
        await expect(.staleGeneration) { _ = try await workflow.evaluate(f.request) }
    }

    func testChangedInstalledRevisionAndUntrustedObservationCannotBeUsed() async throws {
        let f = try RefreshFixture()
        let newRow = try f.record(revision: 2)
        let untrusted = try f.record(level: .claim)
        let evaluator = RefreshEvaluator(try f.status(.good))
        let wrong = f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator, read: { _ in newRow })
        await expect(.staleGeneration) { _ = try await wrong.evaluate(f.request) }
        let notConfirmed = f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator, read: { _ in untrusted })
        let result = try await notConfirmed.evaluate(f.request)
        XCTAssertEqual(result, .blocked(.installedCopyUnavailable))
        let count = await evaluator.calls
        XCTAssertEqual(count, 0)
    }

    func testCancellationAndDeadlineDuringEvidenceReadPreventAdmission() async throws {
        let f = try RefreshFixture()
        let early = RefreshEvaluator(try f.status(.good))
        let earlyWorkflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: early)
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await expect(.cancelled) { _ = try await earlyWorkflow.evaluate(f.request) }
        }.value
        let count = await early.calls
        XCTAssertEqual(count, 0)
        let cancelled = RefreshEvaluator(try f.status(.good), action: { withUnsafeCurrentTask { $0?.cancel() } })
        let cancelledWorkflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: cancelled)
        await Task { await expect(.cancelled) { _ = try await cancelledWorkflow.evaluate(f.request) } }.value
        let expired = RefreshEvaluator(try f.status(.good), action: { f.clock.expire() })
        let expiredWorkflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: expired)
        await expect(.deadlineExceeded) { _ = try await expiredWorkflow.evaluate(f.request) }
    }

    func testAdmissionCannotBeReplayedForAnotherAttemptOrUsedAfterStatusExpires() async throws {
        let f = try RefreshFixture()
        let workflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: RefreshEvaluator(try f.status(.good, until: 2)))
        guard case .ready(let admission) = try await workflow.evaluate(f.request) else {
            return XCTFail("Expected an admission for the original request.")
        }
        let changed = f.requestReplacing(operation: .init(operationID: f.request.operation.operationID,
            attemptID: .init(RefreshFixture.id(88)), requestID: f.request.operation.requestID))
        await expect(.staleGeneration) { _ = try await workflow.revalidate(admission, for: changed) }
        f.clock.advanceWall(by: 2)
        let expired = try await workflow.revalidate(admission, for: f.request)
        XCTAssertEqual(expired, .blocked(.certificateStatusUnknown))
    }

    func testLateKeyLossWinsOverTheEarlierPositiveStatus() async throws {
        let f = try RefreshFixture()
        let owner = RefreshIdentityPort(f)
        let replacement = try f.identityReport(key: .missing, correspondence: .unknown)
        let evaluator = RefreshEvaluator(try f.status(.good), action: { await owner.replace(replacement) })
        let result = try await f.workflow(owner: owner, evaluator: evaluator).evaluate(f.request)
        XCTAssertEqual(result, .blocked(.keyMissing))
    }

    func testFullResignCannotUseRefreshGateAndFailuresAreRedacted() async throws {
        let f = try RefreshFixture()
        let evaluator = RefreshEvaluator(try f.status(.good))
        let workflow = f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator)
        await expect(.invalidInput) { _ = try await workflow.evaluate(f.requestReplacing(command: .fullResign)) }
        let unavailable = f.workflow(owner: RefreshIdentityPort(f), evaluator: evaluator,
            read: { _ in throw PrivateRefreshFixtureError() })
        await expect(.unavailable) { _ = try await unavailable.evaluate(f.request) }
        let count = await evaluator.calls
        XCTAssertEqual(count, 0)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("Expected typed refresh validation failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-fixture"), file: file, line: line)
        } catch {
            XCTFail("Unexpected refresh validation error.", file: file, line: line)
        }
    }
}

private typealias RefreshGate = CertificateValidationBeforeRefresh

private struct RefreshFixture: Sendable {
    let clock = RefreshFixtureClock()
    let instant = Date(timeIntervalSince1970: 1_800_000_000)
    let request: RefreshGate.Request
    let report: IdentityReport
    let reference: IdentityReference
    let material: IdentityCertificateMaterialRead
    let installed: InstalledApplicationRecord

    init(withSigner: Bool = true) throws {
        let installation = InstallationID(Self.id(1))
        let account = AccountID(Self.id(2))
        let teamID = AppleTeamID("TEAM000001")
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        let device = DeviceID(Self.id(3))
        let app = InstalledAppID(Self.id(4))
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("com.example.private-fixture"))
        let scope = try Scope(installationID: installation, accountID: account, teamID: teamID, deviceID: device, appID: .installed(key))
        let identityScope = try Scope(installationID: installation, accountID: account, teamID: teamID)
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 2),
                                             team: .init(rawValue: 3), device: .init(rawValue: 4))
        let ref = try IdentityReference(identityID: .init(rawValue: Self.id(12)), scope: identityScope,
            generations: .init(account: generations.account, team: generations.team),
            inventoryRevision: .init(rawValue: 1), identityRevision: .init(rawValue: 1))
        reference = ref
        let der = Data("private-fixture-certificate".utf8)
        let certificate = try CertificateID(digest: .init(bytes: Data(SHA256.hash(data: der))))
        let fingerprint = try PublicKeyFingerprint(digest: .init(bytes: Data(repeating: 3, count: 32)))
        let signer = SigningIdentityKey(certificateID: certificate, keyID: .init(rawValue: Self.id(9)),
                                       publicKeyFingerprint: fingerprint, accountTeam: team)
        report = try IdentityReport(identityID: ref.identityID, signingKey: signer, keyOwner: .team(team),
            scope: identityScope, generations: ref.generations, revision: ref.identityRevision, lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: .init(certificateID: certificate,
                publicKeyFingerprint: fingerprint, subject: .init(rawValue: "private-fixture custom signer"), issuer: nil,
                teamClaim: team, remoteCertificateID: nil,
                validity: .init(notBefore: instant.addingTimeInterval(-200), notAfter: instant.addingTimeInterval(200)),
                issuerTrust: .trusted, revocation: .init(status: .unknown, evidenceLevel: nil, observedAt: nil)),
            profileMembership: .init(status: .unknown, profileIDs: []), observedAt: instant)
        material = try .init(identity: ref, certificateID: certificate, leafDER: der, issuerDER: Data("fixture issuer".utf8))
        let actualSigner = withSigner ? InstalledSignerReference(identityID: ref.identityID, signingKey: signer) : nil
        let revision = try InstalledApplicationRevision(rawValue: 1)
        let mainPath = try BundleRelativePath(rawValue: "Payload/Demo.app")
        let extensionBinding = try InstalledExtensionRecord(path: .init(rawValue: "Payload/Demo.app/PlugIns/Share.appex"),
            parentPath: mainPath, originalBundleID: .init("com.example.private-fixture.share"),
            effectiveBundleID: .init("com.example.private-fixture.share"))
        installed = try .init(installedApplicationID: app, key: key, revision: revision, scope: scope,
            mainBundlePath: mainPath, originalMainBundleID: .init("com.example.private-fixture"),
            extensions: [extensionBinding], signer: actualSigner, profileBindings: [], version: "2.0",
            installedAt: instant.addingTimeInterval(-100), activity: .active, evidence: .init(level: .independentlyObserved))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 50))
        request = try .init(command: .profileRefresh(trigger: TriggerID(rawValue: Self.id(5))),
            operation: .init(operationID: .init(Self.id(6)), attemptID: .init(Self.id(7)), requestID: .init(Self.id(8))),
            selection: .init(scope: scope, selectedApplications: [.installed(id: app, key: key, revision: revision)],
                configurationRevision: .init(rawValue: 1), generations: generations, interactionPolicy: .foreground, deadline: deadline),
            installed: .init(installedApplicationID: app, key: key, revision: revision, originalMainBundleID: installed.originalMainBundleID,
                signer: actualSigner, extensionBundleIDs: [extensionBinding.effectiveBundleID]),
            identity: ref, policy: .init(use: .appleService, requiresTrustedIssuer: true,
                requiresPositiveRevocationEvidence: true, maximumRevocationEvidenceAgeSeconds: 60))
    }

    func workflow(owner: RefreshIdentityPort, evaluator: RefreshEvaluator,
                  current: RefreshGate.Current? = nil, read: RefreshGate.ReadInstalled? = nil) -> RefreshGate {
        .init(current: current ?? { _ in request.selection }, readInstalled: read ?? { _ in installed },
              identities: owner, evaluator: evaluator, clock: clock, now: { clock.wall() })
    }

    func selection(revision: UInt64) throws -> SelectionContext {
        let prior = request.selection
        return try .init(scope: prior.scope, selectedApplications: prior.selectedApplications,
            configurationRevision: .init(rawValue: revision), generations: prior.generations,
            interactionPolicy: prior.interactionPolicy, deadline: prior.deadline)
    }

    func requestReplacing(command: AppCommand? = nil, operation: OperationIdentity? = nil,
                          identity: IdentityReference? = nil) -> RefreshGate.Request {
        .init(command: command ?? request.command, operation: operation ?? request.operation, selection: request.selection,
              installed: request.installed, identity: identity ?? reference, policy: request.policy)
    }

    func record(revision: UInt64 = 1, level: EvidenceLevel = .independentlyObserved) throws -> InstalledApplicationRecord {
        let r = installed
        return try .init(installedApplicationID: r.installedApplicationID, key: r.key, revision: .init(rawValue: revision),
            scope: r.scope, mainBundlePath: r.mainBundlePath, originalMainBundleID: r.originalMainBundleID,
            extensions: r.extensions, signer: r.signer, profileBindings: r.profileBindings, version: r.version,
            installedAt: r.installedAt, activity: r.activity, evidence: .init(level: level))
    }

    func identityReport(key: IdentityKeyAvailability = .available, correspondence: IdentityKeyCorrespondence = .verified,
                        validity: CertificateValidity? = nil) throws -> IdentityReport {
        let r = report
        let leaf = r.certificate
        return try .init(identityID: r.identityID, signingKey: r.signingKey, keyOwner: r.keyOwner, scope: r.scope,
            generations: r.generations, revision: r.revision, lifecycleStatus: r.lifecycleStatus, keyAvailability: key,
            keyCorrespondence: correspondence, certificate: .init(certificateID: leaf.certificateID,
                publicKeyFingerprint: leaf.publicKeyFingerprint, subject: leaf.subject, issuer: leaf.issuer,
                teamClaim: leaf.teamClaim, remoteCertificateID: nil, validity: validity ?? leaf.validity,
                issuerTrust: leaf.issuerTrust, revocation: leaf.revocation), profileMembership: r.profileMembership, observedAt: r.observedAt)
    }

    func status(_ status: CertificateRevocationStatus, observed: TimeInterval = -1,
                until: TimeInterval = 120) throws -> CertificateStatusEvidence {
        let authenticated = status == .good || status == .revoked
        let action: CertificateStatusNextAction? = switch status {
        case .good: nil
        case .revoked: .replaceCertificate
        case .unavailable, .unknown: .retryWhenAvailable
        }
        return try .init(identity: reference, certificateID: report.certificate.certificateID, status: status,
            evidenceLevel: authenticated ? .cryptographicallyVerified : nil,
            observedAt: authenticated ? instant.addingTimeInterval(observed) : nil,
            platformValidUntil: authenticated ? instant.addingTimeInterval(until) : nil, nextAction: action)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0x40,0,0x80,0,0,0,0,0,0,value))
    }
}

private actor RefreshSelection {
    private(set) var selection: SelectionContext
    init(_ selection: SelectionContext) { self.selection = selection }
    func replace(_ selection: SelectionContext) { self.selection = selection }
}

private actor RefreshEvaluator: CertificateStatusEvaluationPort {
    let evidence: CertificateStatusEvidence
    let action: @Sendable () async -> Void
    private(set) var calls = 0

    init(_ evidence: CertificateStatusEvidence, action: @escaping @Sendable () async -> Void = {}) {
        self.evidence = evidence
        self.action = action
    }

    func evaluateCertificateStatus(_ request: CertificateStatusEvaluationRequest) async throws -> CertificateStatusEvidence {
        calls += 1
        await action()
        return evidence
    }
}

private actor RefreshIdentityPort: IdentitiesPort {
    private var report: IdentityReport
    let material: IdentityCertificateMaterialRead
    private(set) var mutations = 0

    init(_ fixture: RefreshFixture, report: IdentityReport? = nil) {
        self.report = report ?? fixture.report
        material = fixture.material
    }

    func replace(_ value: IdentityReport) { report = value }
    func inspect(_ reference: IdentityReference) async throws -> IdentityReport { report }
    func readCertificateMaterial(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityCertificateMaterialRead { material }
    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport { throw PrivateRefreshFixtureError() }
    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID { try rejectEffect() }
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease { try rejectEffect() }
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt { try rejectEffect() }
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate { try rejectEffect() }
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch { try rejectEffect() }
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID { try rejectEffect() }
    private func rejectEffect<T>() throws -> T {
        mutations += 1
        throw PrivateRefreshFixtureError()
    }
}

private struct PrivateRefreshFixtureError: Error, CustomStringConvertible {
    var description: String { "private-fixture probe error" }
}

private final class RefreshFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var monotonic = MonotonicInstant(uptimeNanoseconds: 1)
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> MonotonicInstant { lock.withLock { monotonic } }
    func wall() -> Date { lock.withLock { date } }
    func advanceWall(by seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    func expire() { lock.withLock { monotonic = .init(uptimeNanoseconds: 50) } }
}
