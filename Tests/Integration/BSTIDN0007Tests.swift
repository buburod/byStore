import ByStoreDomain
import ByStoreWorkflows
import XCTest

final class BSTIDN0007Tests: XCTestCase {
    func testExactRetainedIdentityUsesItsOriginalKeyWithCurrentFreeAndPaidAuthority() async throws {
        for program in [AppleDeveloperProgram.free, .paid] {
            let f = try ReuseFixture(program: program)
            let result = try await f.resolve()
            XCTAssertEqual(result.retained, f.request.retained)
            XCTAssertEqual(result.current, f.observation.current)
            XCTAssertNotEqual(result.current.generations, result.retained.generations)
            XCTAssertEqual(result.lease.selection.identityID, f.request.retained.identityID)
            XCTAssertEqual(result.lease.selection.signingKey, f.request.signingKey)
            XCTAssertEqual(result.lease.keyReference.id, f.observation.retainedBinding.keyReference.id)
            XCTAssertEqual(result.lease.selection.keyGenerations, f.observation.current.generations)
            XCTAssertEqual(result.lease.operation, f.request.operation)
            XCTAssertEqual(result.lease.context, f.request.context)
            XCTAssertEqual(result.lease.deadline, f.observation.deadline)
            let trace = await f.owner.trace
            XCTAssertEqual(trace, ["authority", "material", "confirm"])
            XCTAssertFalse(String(describing: result).contains("private-reuse"))
            XCTAssertFalse(String(reflecting: result).contains(f.observation.currentKey.id.uuidString))
            let preserved = f.owner.preservedBinding
            XCTAssertEqual(preserved, f.observation.retainedBinding)
        }
    }

    func testLocalOnlyAndAccountOnlyScopesRemainAvailableUnderTheAcceptedLocalPolicy() async throws {
        let local = try ReuseFixture(lifecycle: .retainedLocalOnly, use: .localSigning, teamScoped: false)
        let result = try await local.resolve()
        XCTAssertEqual(result.lease.selection.policy.use, .localSigning)
        XCTAssertEqual(result.lease.selection.keyOwner, .account(local.request.owner.accountID))
        XCTAssertNil(result.current.scope.teamID)
        let service = try ReuseFixture(lifecycle: .retainedLocalOnly)
        await expect(.staleGeneration) { _ = try await service.resolve() }
        let trace = await service.owner.trace
        XCTAssertEqual(trace, ["authority", "material"])
    }

    func testSerialMatchCannotAdoptAnotherFingerprintAndSerialMismatchCannotFallback() async throws {
        for fault in [ReuseFault.differentKey, .differentCertificate, .wrongRemoteResource] {
            let f = try ReuseFixture(fault: fault)
            await expect(.staleGeneration) { _ = try await f.resolve() }
            let trace = await f.owner.trace
            XCTAssertEqual(trace, ["authority", "material"])
        }
    }

    func testWrongAccountTeamCredentialOrProtectedScopeCannotReachIssue() async throws {
        for fault in [ReuseFault.foreignInstallation, .wrongTeam, .wrongRealm, .wrongDSID, .wrongSessionPurpose, .foreignProtectedKey] {
            let f = try ReuseFixture(fault: fault)
            await expect(.staleGeneration) { _ = try await f.resolve() }
            let trace = await f.owner.trace
            XCTAssertFalse(trace.contains("confirm"))
        }
    }

    func testForeignOperationAndStaleRevisionsAndGenerationsFailClosed() async throws {
        for fault in [ReuseFault.wrongAttempt, .wrongHistoricalReference, .wrongReportRevision, .staleKeyGeneration, .wrongAccountRevision] {
            let f = try ReuseFixture(fault: fault)
            await expect(.staleGeneration) { _ = try await f.resolve() }
        }
    }

    func testProtectedKeyUnavailableUnverifiedAndRevokedMaterialCannotBeReused() async throws {
        for fault in [ReuseFault.missingKey, .keyMismatch, .revoked, .expiredLeaf, .cachedObservation] {
            let f = try ReuseFixture(fault: fault)
            await expect(.staleGeneration) { _ = try await f.resolve() }
            let trace = await f.owner.trace
            XCTAssertEqual(trace, ["authority", "material"])
        }
    }

    func testAProtectedKeyReferenceCannotBeReplacedByAnotherEvenWithMatchingMetadata() async throws {
        let f = try ReuseFixture(fault: .newKeyReference)
        await expect(.staleGeneration) { _ = try await f.resolve() }
        let retained = f.owner.preservedBinding
        XCTAssertEqual(retained.keyReference, f.observation.retainedBinding.keyReference)
    }

    func testExactCurrentStatusEvidenceHonorsRevocationPolicyAndInventory() async throws {
        let good = try ReuseFixture(requireStatus: true)
        let result = try await good.resolve()
        XCTAssertEqual(result.lease.selection.policy, good.request.policy)
        for fault in [ReuseFault.revocationUnknown, .staleRevocation, .wrongStatusReference] {
            let f = try ReuseFixture(fault: fault, requireStatus: true)
            await expect(.staleGeneration) { _ = try await f.resolve() }
        }
    }

    func testAuthorityChangeAfterMaterialObservationCannotIssueAStaleLease() async throws {
        let f = try ReuseFixture(fault: .differentFinalSession)
        await expect(.staleGeneration) { _ = try await f.resolve() }
        let trace = await f.owner.trace
        XCTAssertEqual(trace, ["authority", "material", "confirm"])
    }

    func testFinalLeaseCannotOutliveFrozenJobCertificateOrStatusAuthority() async throws {
        let shortJob = try ReuseFixture(wallBudget: 0.25)
        let issued = try await shortJob.resolve()
        XCTAssertEqual(issued.lease.deadline.instant.uptimeNanoseconds, 250_000_100)
        let shortLeaf = try ReuseFixture(certificateBudget: 0.5)
        let leafLease = try await shortLeaf.resolve()
        XCTAssertEqual(leafLease.lease.deadline.instant.uptimeNanoseconds, 500_000_100)
        let shortStatus = try ReuseFixture(requireStatus: true, statusBudget: 0.75)
        let statusLease = try await shortStatus.resolve()
        XCTAssertEqual(statusLease.lease.deadline.instant.uptimeNanoseconds, 750_000_100)
    }

    func testCancellationAndDeadlineDuringMaterialReadIssueNoLease() async throws {
        for expire in [false, true] {
            let gate = ReuseGate()
            let f = try ReuseFixture(gate: gate)
            let running = Task { try await f.resolve() }
            await gate.waitUntilParked()
            if expire { f.clock.expire() } else { running.cancel() }
            await gate.release()
            await expect(expire ? .deadlineExceeded : .cancelled) { _ = try await running.value }
            let trace = await f.owner.trace
            XCTAssertEqual(trace, ["authority", "material"])
        }
    }

    func testFailureAndUnknownOutcomePreserveOriginalMaterialAndRedactErrors() async throws {
        for fault in [ReuseFault.storageFailure, .cleanupFailure, .unknownAuthority] {
            let f = try ReuseFixture(fault: fault)
            let code: FailureCode = fault == .unknownAuthority ? .unknownOutcome
                : fault == .cleanupFailure ? .backendFailure : .persistenceFailure
            let failure = await expect(code) { _ = try await f.resolve() }
            if fault == .unknownAuthority { XCTAssertEqual(failure?.effectCertainty, .unknown) }
            let retained = f.owner.preservedBinding
            XCTAssertEqual(retained, f.observation.retainedBinding)
        }
    }

    @discardableResult
    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async -> Failure? {
        do { try await work(); XCTFail("Expected \(code)") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            for value in [String(reflecting: failure), String(describing: failure)] {
                XCTAssertFalse(value.contains("private-reuse"))
            }
            return failure
        } catch { XCTFail("Expected a typed M06 failure") }
        return nil
    }
}

private enum ReuseFault: Equatable, Sendable {
    case none, differentKey, differentCertificate, wrongRemoteResource
    case foreignInstallation, wrongTeam, wrongRealm, wrongDSID, wrongSessionPurpose, foreignProtectedKey
    case wrongAttempt, wrongHistoricalReference, wrongReportRevision, staleKeyGeneration, wrongAccountRevision
    case missingKey, keyMismatch, revoked, expiredLeaf, cachedObservation, newKeyReference
    case revocationUnknown, staleRevocation, wrongStatusReference, differentFinalSession
    case storageFailure, cleanupFailure, unknownAuthority
}

private struct ReuseFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_780_000_000)
    let clock = ReuseClock()
    let owner: ReuseOwner
    let request: CertificateReuse.Request
    let observation: CertificateReuse.Observation

    init(program: AppleDeveloperProgram = .free, lifecycle: IdentityLifecycleStatus = .active, use: IdentityUse = .appleService,
         teamScoped: Bool = true, fault: ReuseFault = .none, requireStatus: Bool = false,
         wallBudget: TimeInterval = 30, certificateBudget: TimeInterval = 60,
         statusBudget: TimeInterval = 20, gate: ReuseGate? = nil) throws {
        let wall = Self.wall
        let now = clock.now()
        let installation = InstallationID(Self.id(1))
        let accountID = AccountID(Self.id(2))
        let teamID = teamScoped ? AppleTeamID("private-reuse-team") : nil
        let team = teamID.map { AccountTeamKey(accountID: accountID, appleTeamID: $0) }
        let accountScope = try Scope(installationID: installation, accountID: accountID)
        let scope = try Scope(installationID: installation, accountID: accountID, teamID: teamID)
        let generations = ContextGenerations(account: .init(rawValue: 8), session: .init(rawValue: 5),
                                             team: teamScoped ? .init(rawValue: 7) : nil)
        let oldGenerations = ContextGenerations(account: .init(rawValue: 3), team: teamScoped ? .init(rawValue: 4) : nil)
        let keyGenerations = ContextGenerations(account: generations.account, team: generations.team)
        let ownerScope = try AccountTeamScope(scope: scope, generations: generations)
        let operation = OperationIdentity(operationID: .init(Self.id(6)), attemptID: .init(Self.id(7)), requestID: .init(Self.id(25)))
        let contextScope = try Scope(installationID: fault == .foreignInstallation ? .init(Self.id(26)) : installation,
                                     accountID: accountID, teamID: fault == .wrongTeam ? .init("private-reuse-other-team") : teamID)
        let context = try FrozenContext(operationID: operation.operationID, scope: contextScope,
            configurationRevision: .init(rawValue: 3), generations: generations,
            deadline: .init(instant: wall.addingTimeInterval(wallBudget)), interactionPolicy: .foreground)
        let policy = try IdentityPolicy(use: use, requiresTrustedIssuer: true, requiresPositiveRevocationEvidence: requireStatus,
                                        maximumRevocationEvidenceAgeSeconds: requireStatus ? 10 : nil)
        let identityID = IdentityID(Self.id(8))
        let inventory = try IdentityInventoryRevision(rawValue: 11)
        let revision = try IdentityRevision(rawValue: 12)
        let original = try IdentityReference(identityID: identityID, scope: scope, generations: oldGenerations,
                                             inventoryRevision: inventory, identityRevision: revision)
        let certID = CertificateID(digest: try Self.digest(13))
        let fingerprint = PublicKeyFingerprint(digest: try Self.digest(14))
        let expectedKey = SigningIdentityKey(certificateID: certID, keyID: .init(Self.id(15)), publicKeyFingerprint: fingerprint, accountTeam: team)
        let remoteID = teamScoped ? AppleResourceID("private-reuse-serial") : nil
        request = .init(retained: original, signingKey: expectedKey, expectedPortalResource: remoteID, owner: ownerScope,
                        operation: operation, context: context, policy: policy,
                        deadline: .init(instant: .init(uptimeNanoseconds: 3_000_000_000)))

        let bindingOwner: KeyOwnerScope = team.map(KeyOwnerScope.team) ?? .account(accountID)
        let historical = VerifiedAppleAccountIdentity(claim: try AppleAccountIdentityClaim(
            realmID: .init("private-reuse-realm"), dsid: .init("private-reuse-dsid")))
        let verified = VerifiedAppleAccountIdentity(claim: try AppleAccountIdentityClaim(
            realmID: .init(fault == .wrongRealm ? "private-reuse-foreign-realm" : "private-reuse-realm"),
            dsid: .init(fault == .wrongDSID ? "private-reuse-foreign-dsid" : "private-reuse-dsid")))
        let membership = team.map { TeamMembershipReference(membershipID: .init(Self.id(21)), accountTeam: $0,
                                                           revision: .init(rawValue: 22)) }
        let snapshots = try membership.map { [try TeamMembershipSnapshot(reference: $0, displayName: "Synthetic",
                                            kind: .individual, program: program, fetchedAt: wall)] } ?? []
        let account = try AccountSnapshot(reference: .init(accountID: accountID, revision: .init(rawValue: 31),
                                                           generation: .init(rawValue: 8)),
            emailLocator: .init(rawValue: "private-reuse@example.invalid"), displayName: nil, verifiedIdentity: verified,
            status: .verified, selectedMembership: membership, memberships: snapshots)
        let reference = try SessionReference(sessionID: .init(Self.id(16)), accountID: accountID,
            accountGeneration: .init(rawValue: 8), sessionGeneration: .init(rawValue: 5),
            providerPolicy: ProviderPolicyReference(providerID: .init("private-reuse-provider"), revision: .init(rawValue: 4)))
        let credential = SecretRef(id: Self.id(17), owner: .accounts, purpose: .accountCredential, scope: accountScope,
                                   generations: .init(account: generations.account, session: generations.session),
                                   protectionClass: .accountCredential)
        let session = try SessionLease(leaseID: Self.id(18), reference: reference, scope: ownerScope,
            purpose: fault == .wrongSessionPurpose ? .portalRead : .signingIdentity, credentialReference: credential,
            deadline: .init(instant: .init(uptimeNanoseconds: 2_500_000_000)), issuedAt: now)
        let alternativeSession = try SessionLease(leaseID: Self.id(28), reference: reference, scope: ownerScope,
            purpose: .signingIdentity, credentialReference: credential, deadline: session.deadline, issuedAt: now)
        let changedAccount = try AccountSnapshot(reference: .init(accountID: accountID, revision: .init(rawValue: 32),
                                                                 generation: .init(rawValue: 8)),
            emailLocator: account.emailLocator, displayName: nil, verifiedIdentity: verified, status: .verified,
            selectedMembership: membership, memberships: snapshots)

        let validity = try CertificateValidity(notBefore: wall.addingTimeInterval(-120),
                                               notAfter: wall.addingTimeInterval(fault == .expiredLeaf ? -1 : certificateBudget))
        let revocation = try CertificateRevocationEvidence(status: fault == .revoked ? .revoked : .unknown,
            evidenceLevel: fault == .revoked ? .independentlyObserved : nil, observedAt: fault == .revoked ? wall : nil)
        func report(key: SigningIdentityKey, generations: ContextGenerations, revision: IdentityRevision,
                    availability: IdentityKeyAvailability, correspondence: IdentityKeyCorrespondence,
                    portalID: AppleResourceID?, observedAt: Date) throws -> IdentityReport {
            let certificate = try CertificateMetadata(certificateID: key.certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
                subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: portalID, validity: validity,
                issuerTrust: .trusted, revocation: revocation)
            return try IdentityReport(identityID: identityID, signingKey: key, keyOwner: bindingOwner, scope: scope,
                generations: generations, revision: revision, lifecycleStatus: lifecycle, keyAvailability: availability,
                keyCorrespondence: correspondence, certificate: certificate,
                profileMembership: .init(status: .unknown, profileIDs: []), observedAt: observedAt)
        }
        let old = try report(key: expectedKey, generations: oldGenerations, revision: revision, availability: .available,
                             correspondence: .verified, portalID: remoteID, observedAt: wall.addingTimeInterval(-10))
        let oldKey = SecretRef(id: Self.id(19), owner: .identities, purpose: .signingKey, scope: scope,
                               generations: oldGenerations, protectionClass: .signingKey)
        let binding = try IdentityKeyBindingRecord(identity: old, keyReference: oldKey)
        let key = try SigningIdentityKey(certificateID: fault == .differentCertificate ? .init(digest: Self.digest(27)) : certID,
            keyID: expectedKey.keyID, publicKeyFingerprint: fault == .differentKey ? .init(digest: Self.digest(32)) : fingerprint,
            accountTeam: team)
        let currentRevision = try fault == .wrongReportRevision ? IdentityRevision(rawValue: 13) : revision
        let currentReference = try IdentityReference(identityID: identityID, scope: scope, generations: keyGenerations,
            inventoryRevision: .init(rawValue: 35), identityRevision: currentRevision)
        let report = try report(key: key, generations: keyGenerations, revision: currentRevision,
                                availability: fault == .missingKey ? .missing : .available,
                                correspondence: fault == .keyMismatch ? .mismatch : .verified,
                                portalID: fault == .wrongRemoteResource ? .init("private-reuse-other-serial") : remoteID,
                                observedAt: fault == .cachedObservation ? wall.addingTimeInterval(-120) : wall)
        let currentKey = SecretRef(id: fault == .newKeyReference ? Self.id(20) : oldKey.id,
            owner: .identities, purpose: .signingKey, scope: fault == .foreignProtectedKey ? accountScope : scope,
            generations: fault == .staleKeyGeneration ? oldGenerations : keyGenerations, protectionClass: .signingKey)
        let status: CertificateStatusEvidence? = requireStatus ? try .init(
            identity: fault == .wrongStatusReference ? original : currentReference, certificateID: certID,
            status: fault == .revocationUnknown ? .unknown : .good,
            evidenceLevel: fault == .revocationUnknown ? nil : .cryptographicallyVerified,
            observedAt: fault == .revocationUnknown ? nil : wall.addingTimeInterval(fault == .staleRevocation ? -11 : 0),
            platformValidUntil: fault == .revocationUnknown ? nil : wall.addingTimeInterval(statusBudget),
            nextAction: fault == .revocationUnknown ? .inspectIdentity : nil) : nil
        let reportedOperation = OperationIdentity(operationID: operation.operationID, attemptID: .init(Self.id(29)),
                                                  requestID: operation.requestID)
        let reportedHistorical = try IdentityReference(identityID: identityID, scope: scope, generations: oldGenerations,
            inventoryRevision: .init(rawValue: 33), identityRevision: revision)
        observation = .init(operation: fault == .wrongAttempt ? reportedOperation : operation, session: session,
            retained: fault == .wrongHistoricalReference ? reportedHistorical : original, retainedBinding: binding,
            retainedAccount: historical, current: currentReference, currentReport: report, currentKey: currentKey,
            statusEvidence: status, deadline: .init(instant: .init(uptimeNanoseconds: 2_000_000_000)))
        owner = ReuseOwner(observation: observation, initial: .init(account: account, session: session),
                           final: .init(account: fault == .wrongAccountRevision ? changedAccount : account,
                                        session: fault == .differentFinalSession ? alternativeSession : session),
                           fault: fault, gate: gate)
    }

    func resolve() async throws -> CertificateReuse.Revalidated {
        let workflow = CertificateReuse(clock: clock, wallNow: { Self.wall },
                                         readAuthority: { try await owner.authority($0) },
                                         inspectProtectedMaterial: { try await owner.inspect($0, $1) },
                                         confirmCurrent: { try await owner.confirm($0, $1) })
        return try await workflow.resolve(request)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7, value))
    }

    static func digest(_ value: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: Data(repeating: value, count: 32)) }
}

private actor ReuseOwner {
    let observation: CertificateReuse.Observation
    let preservedBinding: IdentityKeyBindingRecord
    let initial: CertificateReuse.Authority
    let final: CertificateReuse.Authority
    let fault: ReuseFault
    let gate: ReuseGate?
    private(set) var trace: [String] = []

    init(observation: CertificateReuse.Observation, initial: CertificateReuse.Authority,
         final: CertificateReuse.Authority, fault: ReuseFault, gate: ReuseGate?) {
        self.observation = observation
        preservedBinding = observation.retainedBinding
        self.initial = initial
        self.final = final
        self.fault = fault
        self.gate = gate
    }

    func authority(_ scope: AccountTeamScope) throws -> CertificateReuse.Authority {
        trace.append("authority")
        guard scope == initial.session.scope else { throw rejection(.staleGeneration) }
        return initial
    }

    func inspect(_ request: CertificateReuse.Request, _ session: SessionLease) async throws -> CertificateReuse.Observation {
        trace.append("material")
        guard session == initial.session else { throw rejection(.staleGeneration) }
        await gate?.park()
        if fault == .storageFailure { throw NSError(domain: "private-reuse-storage", code: 95) }
        if fault == .cleanupFailure { throw rejection(.backendFailure, phase: .cleaning) }
        return observation
    }

    func confirm(_ request: CertificateReuse.Request, _ value: CertificateReuse.Observation) throws -> CertificateReuse.Authority {
        trace.append("confirm")
        guard request.operation == value.operation, request.retained == value.retained,
              value.currentKey == observation.currentKey, value.current == observation.current else {
            throw rejection(.staleGeneration)
        }
        if fault == .unknownAuthority { throw rejection(.unknownOutcome, certainty: .unknown) }
        return final
    }

    private func rejection(_ code: FailureCode, phase: FailurePhase = .observing,
                           certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: .init(domain: .security, code: code, phase: phase, retry: .never,
                                      effectCertainty: certainty, recoveryAction: .none),
                operationID: observation.operation.operationID, attemptID: observation.operation.attemptID,
                scope: observation.current.scope)
    }
}

private final class ReuseClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 100
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 3_000_000_000 } }
}

private actor ReuseGate {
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
