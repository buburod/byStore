import struct CryptoKit.SHA256
import Foundation
@_spi(PortalTransport) import ByStoreDomain
import XCTest

final class BSTPOR0009Tests: XCTestCase {
    func testObservationDigestAndFreshBinding() throws {
        let f = try Fixture()
        let first = try f.observe()
        let fresh = try f.observe(request: 14, start: 13, finish: 14)
        XCTAssertEqual(first.digest, fresh.digest)
        XCTAssertEqual(first.digest.digest.hex, "911d13042175b85c4def3ebb4590e9be09c19a1bfe6be8e86181403f62a6f6cb")
        XCTAssertFalse(String(reflecting: first).contains("private-certificate"))
        XCTAssertFalse(String(describing: first.digest).contains(first.digest.digest.hex))
        XCTAssertFalse(PortalCertificateObservationDigest.self is any Codable.Type)
        XCTAssertNoThrow(try f.validate(first, fresh))
        XCTAssertThrowsError(try f.validate(first, first)) { f.expect($0, .staleGeneration) }
        XCTAssertThrowsError(try f.validate(first, f.observe(request: 15, start: 11, finish: 13))) {
            f.expect($0, .staleGeneration)
        }
    }

    func testObservationRejectsIncompleteAmbiguousAndInconsistentListing() throws {
        let f = try Fixture()
        let other = try PortalResourceKey(accountTeam: f.resource.accountTeam, kind: .certificate, resourceID: "different-id")
        let sameContentOtherID = try f.row(resource: other)
        let wrongContent = try f.row(leaf: Data([1, 2, 4]))
        let foreign = try PortalResourceKey(accountTeam: AccountTeamKey(
            accountID: f.resource.accountTeam.accountID, appleTeamID: AppleTeamID(rawValue: "OTHER-TEAM")),
            kind: .certificate, resourceID: "private-other")
        for rows in [[], [sameContentOtherID], [wrongContent], [try f.row(status: .revoked)],
                     [try f.row(status: .expired)], [try f.row(status: .unknown)],
                     [try f.row(), sameContentOtherID]] {
            XCTAssertThrowsError(try f.observe(rows: rows)) { f.expect($0, .unavailable) }
        }
        XCTAssertThrowsError(try f.observe(completeness: .incomplete)) { f.expect($0, .unavailable) }
        for rows in [[try f.row(), try f.row()], [try f.row(), try f.row(status: .revoked)],
                     [try f.row(), try f.row(resource: foreign)]] {
            XCTAssertThrowsError(try f.observe(rows: rows)) { f.expect($0, .staleGeneration) }
        }
        let wrongMaterial = try IdentityCertificateMaterialRead(
            identity: f.identity, certificateID: f.material.certificateID, leafDER: Data([4, 5, 6]), issuerDER: nil
        )
        XCTAssertThrowsError(try f.observe(material: wrongMaterial)) { f.expect($0, .staleGeneration) }
    }

    func testDigestBindsTargetAndExactEffectAndIndependentRevisions() throws {
        let f = try Fixture()
        let first = try f.observe()
        let fresh = try f.observe(request: 14, start: 13, finish: 14)
        let changed = try PortalResourceKey(accountTeam: f.resource.accountTeam, kind: .certificate, resourceID: "private-changed")
        let freshOther = try f.observe(resource: changed, rows: [f.row(resource: changed)], request: 14, start: 13, finish: 14)
        XCTAssertNotEqual(first.digest, freshOther.digest)
        XCTAssertThrowsError(try f.validate(first, freshOther)) { f.expect($0, .staleGeneration) }
        XCTAssertThrowsError(try f.validate(first, fresh, effect: f.effect(first, id: EffectID(rawValue: Fixture.id(33))))) {
            f.expect($0, .staleGeneration)
        }
        XCTAssertThrowsError(try f.validate(first, fresh, effect: f.effect(first, prior: f.otherDigest))) {
            f.expect($0, .staleGeneration)
        }
        XCTAssertThrowsError(try f.validate(first, fresh, effect: f.effect(first, subjects: f.identityEffect.subjectIDs))) {
            f.expect($0, .staleGeneration)
        }
        let laterIdentity = try IdentityReference(
            identityID: f.identity.identityID, scope: f.identity.scope, generations: f.identity.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 3), identityRevision: f.identity.identityRevision
        )
        XCTAssertThrowsError(try f.validate(first, fresh, currentIdentity: laterIdentity)) {
            f.expect($0, .staleGeneration)
        }
        XCTAssertThrowsError(try f.validate(first, fresh, configurationRevision: ConfigurationRevision(rawValue: 9))) {
            f.expect($0, .staleGeneration)
        }
        XCTAssertThrowsError(try f.validate(first, fresh, at: f.binding.intent.deadline.instant)) {
            f.expect($0, .deadlineExceeded)
        }
    }

    func testPurposeIsolationAndRouteSpecificStatus() throws {
        let f = try Fixture()
        XCTAssertThrowsError(try f.makeBinding(signing: f.portalSession)) { f.expect($0, .staleGeneration) }
        XCTAssertThrowsError(try f.makeBinding(portal: f.signingSession)) { f.expect($0, .staleGeneration) }
        XCTAssertThrowsError(try f.makeBinding(operation: f.binding.intent.operation)) { f.expect($0, .staleGeneration) }
        let free = try f.makeBinding(route: .developerServices2)
        XCTAssertThrowsError(try f.observe(binding: free)) { f.expect($0, .unavailable) }
        let omitted = try PortalCertificateListRow(resource: f.resource, leafDER: f.leaf, status: nil)
        let listed = try f.observe(binding: free, rows: [omitted])
        XCTAssertEqual(listed.status, .unknown)
        XCTAssertThrowsError(try f.observe(rows: [omitted])) { f.expect($0, .unavailable) }
        XCTAssertThrowsError(try f.observe(binding: free, rows: [f.row(status: .unknown)])) {
            f.expect($0, .unavailable)
        }
        XCTAssertThrowsError(try f.observe(binding: free, rows: [omitted, omitted])) { f.expect($0, .staleGeneration) }
        XCTAssertThrowsError(try f.validate(listed, f.observe(request: 14, start: 13, finish: 14))) {
            f.expect($0, .staleGeneration)
        }
        let first = try f.observe()
        let fresh = try f.observe(request: 14, start: 13, finish: 14)
        XCTAssertThrowsError(try f.validate(first, fresh, session: f.signingSession)) {
            f.expect($0, .staleGeneration)
        }
        let foreign = try f.session(purpose: .portalMutation, lease: 31)
        XCTAssertThrowsError(try f.validate(first, fresh, session: foreign)) { f.expect($0, .staleGeneration) }
        XCTAssertEqual(Set(OperationOwner.allCases), [.artifacts, .appManagement, .backups, .developerTools])
    }

    func testCancellationPreventsNewAdmission() async throws {
        let f = try Fixture()
        let first = try f.observe()
        let fresh = try f.observe(request: 14, start: 13, finish: 14)
        let code = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try f.validate(first, fresh)
                return nil as FailureCode?
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }.value
        XCTAssertEqual(code, .cancelled)
    }
}

private struct Fixture: Sendable {
    let identity: IdentityReference
    let material: IdentityCertificateMaterialRead
    let identityEffect: EffectIntent
    let signingSession: SessionLease
    let portalSession: SessionLease
    let binding: PortalCertificateRevocationBinding
    let resource: PortalResourceKey
    let leaf = Data([1, 2, 3])
    let otherDigest: SHA256Digest

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, value))
    }

    static func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: id(value)), attemptID: AttemptID(rawValue: id(value)))
    }

    init() throws {
        otherDigest = try SHA256Digest(bytes: Data(repeating: 5, count: 32))
        let installation = InstallationID(rawValue: Self.id(1))
        let accountID = AccountID(rawValue: Self.id(2))
        let teamID = AppleTeamID(rawValue: "PRIVATE-TEAM")
        let owner = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let team = try AccountTeamScope(installationID: installation, accountID: accountID,
                                        accountGeneration: AccountGeneration(rawValue: 1),
                                        sessionGeneration: SessionGeneration(rawValue: 2), teamID: teamID,
                                        teamGeneration: TeamGeneration(rawValue: 3))
        resource = try PortalResourceKey(accountTeam: owner, kind: .certificate, resourceID: "private-certificate")
        identity = try IdentityReference(
            identityID: IdentityID(rawValue: Self.id(3)), scope: team.scope,
            generations: ContextGenerations(account: team.generations.account, team: team.generations.team),
            inventoryRevision: IdentityInventoryRevision(rawValue: 2), identityRevision: IdentityRevision(rawValue: 1)
        )
        let certificate = try CertificateID(digest: SHA256Digest(bytes: Data(SHA256.hash(data: leaf))))
        material = try IdentityCertificateMaterialRead(identity: identity, certificateID: certificate, leafDER: leaf, issuerDER: nil)
        let key = SigningIdentityKey(certificateID: certificate, keyID: KeyID(rawValue: Self.id(4)),
                                     publicKeyFingerprint: PublicKeyFingerprint(digest: otherDigest), accountTeam: owner)
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
        let operation = Self.operation(5)
        let effectID = EffectID(rawValue: Self.id(6))
        let intent = try IdentityEffectPrecondition(
            operation: operation, effectID: effectID, identityID: identity.identityID, signingKey: key,
            scope: team, revision: identity.identityRevision, priorStateDigest: otherDigest,
            desiredStateDigest: otherDigest, deadline: deadline
        )
        identityEffect = EffectIntent(
            operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: otherDigest), kind: .portalMutation,
            scope: team.scope, generations: team.generations, subjectIDs: [.team(owner), .certificate(certificate)],
            desiredDigest: otherDigest, priorDigest: otherDigest, deadline: deadline, requiresObservation: true
        )
        let session = SessionReference(
            sessionID: SessionID(rawValue: Self.id(7)), accountID: accountID,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "synthetic"),
                                                        revision: ProviderConfigurationRevision(rawValue: 1))
        )
        let ref = SecretRef(id: Self.id(8), owner: .accounts, purpose: .accountCredential,
                            scope: try Scope(installationID: installation, accountID: accountID),
                            generations: ContextGenerations(account: team.generations.account, session: team.generations.session),
                            protectionClass: .accountCredential)
        signingSession = try SessionLease(leaseID: Self.id(9), reference: session, scope: team, purpose: .signingIdentity,
                                          credentialReference: ref, deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1))
        portalSession = try SessionLease(leaseID: Self.id(10), reference: session, scope: team, purpose: .portalMutation,
                                         credentialReference: ref, deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1))
        binding = try PortalCertificateRevocationBinding(
            intent: intent, identityEffect: identityEffect, identity: identity,
            configurationRevision: ConfigurationRevision(rawValue: 4), operation: Self.operation(11),
            effectID: EffectID(rawValue: Self.id(12)), route: .developerPortal,
            signingSession: signingSession, portalSession: portalSession, at: MonotonicInstant(uptimeNanoseconds: 2)
        )
    }

    func makeBinding(
        signing: SessionLease? = nil, portal: SessionLease? = nil,
        operation: OperationIdentity? = nil, route: PortalCertificateListRoute = .developerPortal
    ) throws -> PortalCertificateRevocationBinding {
        try PortalCertificateRevocationBinding(
            intent: binding.intent, identityEffect: identityEffect, identity: identity,
            configurationRevision: binding.configurationRevision, operation: operation ?? binding.operation,
            effectID: binding.effectID, route: route, signingSession: signing ?? signingSession,
            portalSession: portal ?? portalSession, at: MonotonicInstant(uptimeNanoseconds: 2)
        )
    }

    func session(purpose: ApplePurpose, lease: UInt8) throws -> SessionLease {
        try SessionLease(leaseID: Self.id(lease), reference: portalSession.reference, scope: portalSession.scope,
                         purpose: purpose, credentialReference: portalSession.credentialReference,
                         deadline: portalSession.deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1))
    }

    func row(resource: PortalResourceKey? = nil, leaf: Data? = nil, status: PortalCertificateStatus = .active) throws
    -> PortalCertificateListRow {
        try PortalCertificateListRow(resource: resource ?? self.resource, leafDER: leaf ?? self.leaf, status: status)
    }

    func observe(
        binding: PortalCertificateRevocationBinding? = nil, resource: PortalResourceKey? = nil,
        material: IdentityCertificateMaterialRead? = nil, rows: [PortalCertificateListRow]? = nil,
        completeness: PortalCertificateListCompleteness = .complete,
        request: UInt8 = 13, start: UInt64 = 10, finish: UInt64 = 12
    ) throws -> PortalCertificateObservation {
        let resolved = binding ?? self.binding
        return try PortalCertificateObservation(
            binding: resolved, resource: resource ?? self.resource, material: material ?? self.material,
            rows: rows ?? [row()], completeness: completeness, route: resolved.route,
            requestID: RequestID(rawValue: Self.id(request)), startedAt: MonotonicInstant(uptimeNanoseconds: start),
            completedAt: MonotonicInstant(uptimeNanoseconds: finish), session: portalSession,
            at: MonotonicInstant(uptimeNanoseconds: 15)
        )
    }

    func effect(
        _ first: PortalCertificateObservation, id: EffectID? = nil, prior: SHA256Digest? = nil,
        subjects: [EvidenceSubjectID]? = nil
    ) -> EffectIntent {
        EffectIntent(
            operationID: binding.operation.operationID, effectID: id ?? binding.effectID,
            attemptID: binding.operation.attemptID, planVersion: identityEffect.planVersion, kind: .portalMutation,
            scope: binding.intent.scope.scope, generations: binding.intent.scope.generations,
            subjectIDs: subjects ?? [.team(resource.accountTeam), resource.evidenceSubject],
            desiredDigest: otherDigest, priorDigest: prior ?? first.digest.digest,
            deadline: binding.intent.deadline, requiresObservation: true
        )
    }

    func validate(
        _ first: PortalCertificateObservation, _ fresh: PortalCertificateObservation, effect: EffectIntent? = nil,
        session: SessionLease? = nil, currentIdentity: IdentityReference? = nil,
        configurationRevision: ConfigurationRevision? = nil,
        at now: MonotonicInstant = MonotonicInstant(uptimeNanoseconds: 15)
    ) throws {
        try first.validateFresh(fresh, effect: effect ?? self.effect(first), session: session ?? portalSession,
                                currentIdentity: currentIdentity ?? identity,
                                currentConfigurationRevision: configurationRevision ?? binding.configurationRevision, at: now)
    }

    func expect(_ error: Error, _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        XCTAssertFalse(String(reflecting: error).contains("PRIVATE-TEAM"), file: file, line: line)
        XCTAssertFalse(String(describing: error).contains("private-certificate"), file: file, line: line)
    }
}
