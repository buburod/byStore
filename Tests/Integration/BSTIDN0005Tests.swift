@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTIDN0005Tests: XCTestCase {
    func testDiscoveryReadsPersistedM06InventoryAcrossRestartWithoutChangingOwnerState() async throws {
        let fixture = try IDN0005PersistenceFixture()
        defer { fixture.removeTemporaryStore() }

        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initialStoreRevision = try await store.revision(
            for: fixture.scope,
            generations: fixture.generations
        )
        let binding = try fixture.identityBinding()
        let saved = try await repository.save(
            binding,
            batchID: fixture.id(20),
            operation: fixture.operation(21),
            expectedStoreRevision: initialStoreRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.operationDeadline
        )
        XCTAssertEqual(saved.disposition, .committed)

        let firstResult = try await fixture.discover(using: repository)
        XCTAssertEqual(firstResult.certificates.count, 1)
        XCTAssertEqual(firstResult.identities.count, 1)
        XCTAssertEqual(firstResult.certificates[0].exactIdentityIDs, [fixture.identityID])
        XCTAssertEqual(firstResult.identities[0].identityID, fixture.identityID)
        XCTAssertEqual(firstResult.identities[0].lifecycleStatus, .unknown)

        let firstInventoryPage = try await repository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        let firstInventoryRevision = firstInventoryPage.inventoryRevision
        guard case .complete(let firstAttestation) = firstInventoryPage.end else {
            XCTFail("The persisted M06 identity must enumerate as complete.")
            try await store.close()
            return
        }
        XCTAssertEqual(firstAttestation.scannedCount, 1)

        try await store.close()
        let reopenedStore = fixture.makeStore()
        _ = try await reopenedStore.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopenedStore, schema: fixture.schema)
        let reopenedPage = try await reopenedRepository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(reopenedPage.inventoryRevision, firstInventoryRevision)
        let reopenedResult = try await fixture.discover(using: reopenedRepository)

        // Inventory attestations are fresh read receipts, so their random receipt IDs differ
        // across reads. Compare the durable identities and discovery observations instead.
        XCTAssertEqual(reopenedResult.scope, firstResult.scope)
        XCTAssertEqual(reopenedResult.portalSnapshotRevision, firstResult.portalSnapshotRevision)
        XCTAssertEqual(reopenedResult.portalPageCount, firstResult.portalPageCount)
        XCTAssertEqual(reopenedResult.certificates, firstResult.certificates)
        XCTAssertEqual(reopenedResult.identities.map(\.identityID), firstResult.identities.map(\.identityID))
        XCTAssertEqual(reopenedResult.identities.map(\.identityRevision), firstResult.identities.map(\.identityRevision))
        XCTAssertEqual(reopenedResult.certificates[0].exactIdentityIDs, [fixture.identityID])
        XCTAssertEqual(reopenedResult.identities[0].lifecycleStatus, .unknown)
        XCTAssertEqual(reopenedResult.identities[0].identityRevision, try IdentityRevision(rawValue: 1))
        XCTAssertEqual(reopenedResult.identityInventoryAttestation.inventoryRevision, firstInventoryRevision)
        XCTAssertEqual(reopenedResult.identityInventoryAttestation.scannedCount, 1)
        let afterDiscovery = try await reopenedRepository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(afterDiscovery.inventoryRevision, firstInventoryRevision)
        guard case .complete(let afterAttestation) = afterDiscovery.end else {
            XCTFail("Discovery must not damage or partially rewrite the persisted inventory.")
            try await reopenedStore.close()
            return
        }
        XCTAssertEqual(afterAttestation.scannedCount, 1)
        try await reopenedStore.close()
    }
}

private struct IDN0005PersistenceFixture {
    let rootURL: URL
    let installationID = InstallationID(rawValue: idn0005PersistenceID(1))
    let accountID = AccountID(rawValue: idn0005PersistenceID(2))
    let appleTeamID = AppleTeamID("TIDN0005")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let teamGeneration = TeamGeneration(rawValue: 5)
    let sessionGeneration = SessionGeneration(rawValue: 4)
    let scope: Scope
    let generations: ContextGenerations
    let accountTeamScope: AccountTeamScope
    let accountTeam: AccountTeamKey
    let identityID = IdentityID(rawValue: idn0005PersistenceID(10))
    let schema: StoreSchema
    let operationDeadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 50_000))
    let clock = IDN0005TestClock()

    init() throws {
        let configuredRoot = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(
            at: configuredRoot,
            withIntermediateDirectories: true
        )
        rootURL = configuredRoot.appendingPathComponent("BSTIDN0005-\(UUID().uuidString)", isDirectory: true)
        scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: appleTeamID
        )
        generations = ContextGenerations(account: accountGeneration, team: teamGeneration)
        accountTeamScope = try AccountTeamScope(
            scope: scope,
            generations: ContextGenerations(
                account: accountGeneration,
                session: sessionGeneration,
                team: teamGeneration
            )
        )
        accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: appleTeamID)
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: idn0005PersistenceID(4)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
    }

    func makeStore() -> PrivateStore {
        PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
    }

    func identityBinding() throws -> IdentityKeyBindingRecord {
        let digest = try SHA256Digest(bytes: Data(repeating: 0x44, count: 32))
        let certificateID = CertificateID(digest: digest)
        let fingerprint = PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x55, count: 32)))
        let signingKey = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: idn0005PersistenceID(11)),
            publicKeyFingerprint: fingerprint,
            accountTeam: accountTeam
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: fingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=IDN0005 persisted fixture"),
            issuer: nil,
            teamClaim: accountTeam,
            remoteCertificateID: AppleResourceID("PERSISTED-CERT-SERIAL"),
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        let report = try IdentityReport(
            identityID: identityID,
            signingKey: signingKey,
            keyOwner: .team(accountTeam),
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .active,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let keyReference = SecretRef(
            id: idn0005PersistenceID(12),
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        return try IdentityKeyBindingRecord(identity: report, keyReference: keyReference)
    }

    func discover(using repository: IdentitiesRepository) async throws -> CertificateDiscoverySnapshot {
        let page = try PortalPageRequest(limit: 50)
        let key = try PortalResourceKey(
            accountTeam: accountTeam,
            kind: .certificate,
            resourceID: "PERSISTED-CERT-SERIAL"
        )
        let portalCertificate = try PortalCertificateDescriptor(
            key: key,
            certificateID: identityBinding().identity.certificate.certificateID,
            publicKeyFingerprint: identityBinding().identity.certificate.publicKeyFingerprint,
            status: .unknown,
            version: .server(PortalResourceRevision(rawValue: "portal-resource-1")),
            expiresAt: nil
        )
        let snapshot = try PortalSnapshot(
            scope: accountTeamScope,
            kind: .certificate,
            revision: PortalSnapshotRevision(rawValue: 6),
            page: page,
            resources: [.certificate(portalCertificate)],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let session = try makeSession()
        let request = try CertificateDiscoveryRequest(
            session: session,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 40_000)),
            runningApplicationCertificateSerial: AppleResourceID("PERSISTED-CERT-SERIAL")
        )
        return try await CertificateDiscovery(
            portal: IDN0005PortalFake(snapshot: snapshot),
            identities: PersistedIdentityReader(repository: repository),
            clock: clock
        ).discover(request)
    }

    private func makeSession() throws -> SessionLease {
        let providerPolicy = try ProviderPolicyReference(
            providerID: ProviderID("fixture-provider"),
            revision: ProviderConfigurationRevision(rawValue: 1)
        )
        let reference = SessionReference(
            sessionID: SessionID(rawValue: idn0005PersistenceID(13)),
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            providerPolicy: providerPolicy
        )
        let accountScope = try Scope(installationID: installationID, accountID: accountID)
        let credential = SecretRef(
            id: idn0005PersistenceID(14),
            owner: .accounts,
            purpose: .accountCredential,
            scope: accountScope,
            generations: ContextGenerations(account: accountGeneration, session: sessionGeneration),
            protectionClass: .accountCredential
        )
        return try SessionLease(
            leaseID: idn0005PersistenceID(15),
            reference: reference,
            scope: accountTeamScope,
            purpose: .portalRead,
            credentialReference: credential,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 45_000)),
            issuedAt: MonotonicInstant(uptimeNanoseconds: 100)
        )
    }

    func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: idn0005PersistenceID(value)),
            attemptID: AttemptID(rawValue: idn0005PersistenceID(value &+ 1)),
            requestID: RequestID(rawValue: idn0005PersistenceID(value &+ 2))
        )
    }

    func id(_ value: UInt8) -> UUID { idn0005PersistenceID(value) }

    func removeTemporaryStore() {
        guard FileManager.default.fileExists(atPath: rootURL.path) else { return }
        do {
            try FileManager.default.removeItem(at: rootURL)
        } catch {
            XCTFail("Could not remove the test-owned temporary store.")
        }
    }

}

private func idn0005PersistenceID(_ value: UInt8) -> UUID {
    UUID(uuid: (0xBD, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
}

private struct IDN0005TestClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private struct IDN0005PortalFake: PortalPort {
    let snapshot: PortalSnapshot

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot { snapshot }
    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw unavailable(session.scope.scope) }
    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw unavailable(session.scope.scope)
    }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw unavailable(session.scope.scope)
    }

    private func unavailable(_ scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ), scope: scope)
    }
}

private struct PersistedIdentityReader: IdentitiesPort {
    let repository: IdentitiesRepository

    func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage {
        try await repository.enumerate(request)
    }

    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        try await repository.inspect(reference)
    }

    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID { throw unavailable(request.scope.scope) }
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease { throw unavailable(nil) }
    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport { throw unavailable(nil) }
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt { throw unavailable(session.scope.scope) }
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate { throw unavailable(input.scope) }
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch { throw unavailable(candidate.scope) }
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID { throw unavailable(candidate.scope) }
    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission { throw unavailable(request.identity.scope) }
    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt { throw unavailable(request.identity.scope) }

    private func unavailable(_ scope: Scope?) -> Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ), scope: scope)
    }
}
