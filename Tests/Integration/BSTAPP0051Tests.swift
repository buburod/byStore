@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@_spi(PortalComposition) @_spi(PrivateStore) @_spi(RemoteAccountComposition) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CryptoKit
import Foundation
import Security
import XCTest
@testable import ByStore

@MainActor
final class BSTAPP0051Tests: XCTestCase {
    func testStartupUsesOneWriterFromAccountSelectionToRetainedProfileAndReopens() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await refused(.unavailable) { _ = try await fixture.services() }
        try await fixture.select()
        let signer = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let services = try await fixture.services()
        let input = try fixture.request(signer, profile: profile, using: services)
        let planned = try await services.plan(input)
        XCTAssertEqual(planned.plan.authorization.scope, fixture.scope)
        XCTAssertEqual(planned.signer.selection.signingKey, fixture.signingKey)
        XCTAssertEqual(planned.plan.profileSources.map(\.source), [.exactReusableProfile(profile)])
        XCTAssertEqual(planned.plan.authorization.portalSnapshots.map(\.kind), [.certificate, .device])

        guard case .prepared(let prepared) = try await fixture.acquire(planned, using: services) else {
            return XCTFail("Expected M07 writer readback")
        }
        XCTAssertEqual(prepared.profiles.assignments.map(\.profile.profileID), [profile])
        XCTAssertEqual(prepared.file(for: fixture.target.path)?.digest, profile.digest)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
        let recovered = try await fixture.reopen()
        let draft = try await fixture.profiles(in: recovered).historicalDraft(input.signer.operation,
            revision: prepared.profiles.revision, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertTrue(draft?.hasExactFileBindings == true)
        XCTAssertEqual(draft?.profiles.assignments, prepared.profiles.assignments)
        let retained = try await IdentitiesRepository(store: recovered, schema: fixture.schema).inspect(signer)
        XCTAssertEqual(retained.keyAvailability, .unknown)
        try await recovered.close()
    }

    func testCertificateListingAndFreeTierMetadataAloneCannotAuthorize() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let services = try await fixture.services()
        let missing = try IdentityReference(identityID: fixture.identity, scope: fixture.scope.scope,
            generations: fixture.keyGenerations, inventoryRevision: .init(rawValue: 1), identityRevision: .init(rawValue: 1))
        try await refused(.staleGeneration) {
            _ = try await services.plan(fixture.request(missing, profile: fixture.profileID, using: services))
        }
        let signer = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let weaker = try await fixture.services(program: .free, status: .unavailable)
        try await refused(.unavailable) { _ = try await weaker.plan(fixture.request(signer, profile: profile, using: weaker)) }
        let noDeviceProof = try await fixture.services(enabledDevice: false)
        try await refused(.integrityFailure) {
            _ = try await noDeviceProof.plan(fixture.request(signer, profile: profile, using: noDeviceProof))
        }
        let correct = try await services.plan(fixture.request(signer, profile: profile, using: services))
        XCTAssertEqual(correct.signer.selection.signingKey.certificateID, fixture.signingKey.certificateID)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
    }

    func testStoredKeyReferenceCannotSubstituteForTheProtectedKey() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let signer = try await fixture.retainSigner(storeKey: false)
        let profile = try await fixture.retainProfile()
        let services = try await fixture.services()
        try await refused(.unavailable) {
            _ = try await services.plan(fixture.request(signer, profile: profile, using: services))
        }
        let repository = IdentitiesRepository(store: fixture.store, schema: fixture.schema)
        let retained = try await repository.inspect(signer)
        XCTAssertEqual(retained.keyAvailability, .unknown)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
    }

    func testFailedProfileLeavesPreviousAssignmentsAndTeamChangeFencesOldLease() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let signer = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let services = try await fixture.services()
        let good = try await services.plan(fixture.request(signer, profile: profile, using: services))
        guard case .prepared(let prepared) = try await fixture.acquire(good, using: services) else {
            return XCTFail("Expected committed assignment")
        }
        let absent = ProfileID(digest: try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 81, count: 32)))
        let missing = try await services.plan(fixture.request(signer, profile: absent, using: services))
        let before = try await fixture.revision()
        try await refused(.unavailable) { _ = try await fixture.acquire(missing, using: services) }
        let after = try await fixture.revision()
        XCTAssertEqual(before, after)
        let lastGood = try await fixture.profiles(in: fixture.store).historicalDraft(good.signer.operation,
            revision: prepared.profiles.revision, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(lastGood?.profiles.assignments, prepared.profiles.assignments)
        try await fixture.select(next: true)
        try await refused(.staleGeneration) { _ = try await fixture.acquire(good, using: services) }
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
    }

    func testCancellationInPortalReadDoesNotPublish() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let signer = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let services = try await fixture.services()
        fixture.wire.onRead { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let work = Task { try await services.plan(fixture.request(signer, profile: profile, using: services)) }
        do {
            _ = try await work.value
            XCTFail("Cancelled read published a plan")
        } catch is CancellationError {
            XCTAssertTrue(work.isCancelled)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        XCTAssertEqual(fixture.wire.requests.count, 1)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
    }

    func testProtectedTransferUsesTheComposedLeaseRegistryAndSeparateOwnerConsent() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let identity = try await fixture.retainSigner()
        let services = try await fixture.services(approveIdentity: true)
        let changed = try await services.changeExportability(.init(identity: identity, operation: fixture.operation(),
            state: .exportable, ownerScope: fixture.scope, deadline: fixture.deadline), interaction: .foreground)
        let transfer = fixture.operation()
        let destination = fixture.recipient.binding
        let request = try IdentityProtectedDestinationRequest(identity: changed, operation: transfer, purpose: .portableExport,
            destination: destination.destination, recipientID: destination.recipientID, deadline: fixture.deadline)
        let password = Data("controlled-transfer-passphrase".utf8)
        let passphrase = fixture.input(.exportPassphrase, operation: transfer, contents: password)
        let protection = ExportProtection(owner: .identities, purpose: .identityExport, recipientID: destination.recipientID,
            destination: destination.destination, format: .pkcs12Identity, mode: .encrypted, explicitConsent: true,
            requiresPassphrase: true, passphrase: passphrase)
        guard case .delivered = try await services.exportIdentity(request, protection: protection, interaction: .foreground) else {
            return XCTFail("Expected M06 to deliver the encrypted fixture")
        }
        let container = try XCTUnwrap(fixture.recipient.output)
        XCTAssertNil(container.range(of: fixture.key))
        XCTAssertNil(container.range(of: password))
        let receiving = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await receiving.cleanup() }
        try await receiving.start()
        try await receiving.select()
        let target = try await receiving.services(approveIdentity: true)
        let op = receiving.operation()
        let material = receiving.input(.signingKey, operation: op, contents: container)
        let secret = receiving.input(.identityImportPassword, operation: op, contents: password)
        let importRequest = try ProtectedIdentityInput(operation: op, scope: receiving.scope.scope,
            generations: receiving.keyGenerations, material: material, password: secret, format: .pkcs12,
            maximumByteCount: container.count, deadline: receiving.deadline)
        guard case .imported(let imported) = try await target.importIdentity(importRequest, interaction: .foreground) else {
            return XCTFail("Expected protected import through the receiving M06 owner")
        }
        let reopened = try await receiving.reopen()
        let repository = IdentitiesRepository(store: reopened, schema: receiving.schema)
        let saved = try await repository.read(identityID: imported, scope: receiving.scope.scope,
                                               generations: receiving.keyGenerations)
        XCTAssertEqual(saved?.report.signingKey.certificateID, fixture.signingKey.certificateID)
        XCTAssertEqual(saved?.report.signingKey.publicKeyFingerprint, fixture.signingKey.publicKeyFingerprint)
        XCTAssertEqual(saved?.report.keyAvailability, .unknown)
        try await reopened.close()
    }

    func testAbandonmentCancelsOnlyThePreparedCertificateAndSurvivesReopen() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let identity = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let service = try await fixture.services(mutation: true)
        let input = try fixture.request(identity, profile: profile, using: service)
        let plan = try await service.plan(input)
        guard case .prepared(let prepared) = try await fixture.acquire(plan, using: service) else {
            return XCTFail("Expected a last-good assignment")
        }
        let first = try fixture.acquisition()
        let name = try PortalDisplayName(rawValue: "Checkpoint")
        let held = try await service.prepareCertificate(first, name: name, usage: .development)
        XCTAssertEqual(held.state, .resourceOwned)
        guard case .recoveryRequired(let recovered, nil) = try await service.reconcileCertificate(first) else {
            return XCTFail("Observation alone must leave the prepared acquisition recoverable")
        }
        XCTAssertEqual(recovered, held)
        let next = try fixture.acquisition()
        try await refused(.staleGeneration) {
            _ = try await service.prepareCertificate(next, name: name, usage: .development)
        }
        guard case .declined(.cancelled, nil) = try await service.cancelCertificate(first) else {
            return XCTFail("Expected explicit abandonment before dispatch")
        }
        let stopped = try await fixture.lifecycle(first, in: fixture.store)
        XCTAssertEqual(stopped.state, .cancelled)
        XCTAssertEqual(stopped.transitionSequence, held.transitionSequence + 1)
        XCTAssertEqual(stopped.keyReference, held.keyReference)
        XCTAssertNil(stopped.acquisitionBinding?.dispatch)
        let following = try await service.prepareCertificate(next, name: name, usage: .development)
        XCTAssertEqual(following.state, .resourceOwned)
        let revision = try await fixture.revision()
        guard case .declined(.cancelled, nil) = try await service.cancelCertificate(first) else {
            return XCTFail("Repeated abandonment must return the original outcome")
        }
        let after = try await fixture.revision()
        XCTAssertEqual(revision, after)
        let unchanged = try await fixture.lifecycle(next, in: fixture.store)
        XCTAssertEqual(unchanged, following)
        // Lifecycle writes advance the inventory, even when the retained identity is unchanged.
        try await refused(.staleGeneration) { _ = try await service.plan(input) }
        let owner = IdentitiesRepository(store: fixture.store, schema: fixture.schema)
        let page = try await owner.enumerate(.init(scope: fixture.scope.scope, generations: fixture.keyGenerations))
        XCTAssertEqual(page.entries.count, 1)
        let refreshed = try XCTUnwrap(page.entries.first)
        XCTAssertEqual(refreshed.identityID, identity.identityID)
        XCTAssertEqual(refreshed.identityRevision, identity.identityRevision)
        XCTAssertNotEqual(refreshed.inventoryRevision, identity.inventoryRevision)
        let current = try await service.plan(fixture.request(refreshed, profile: profile, using: service))
        XCTAssertEqual(current.signer.keyReference, plan.signer.keyReference)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)

        let reopened = try await fixture.reopen()
        let terminal = try await fixture.lifecycle(first, in: reopened)
        let pending = try await fixture.lifecycle(next, in: reopened)
        XCTAssertEqual(terminal, stopped)
        XCTAssertEqual(pending, following)
        let draft = try await fixture.profiles(in: reopened).historicalDraft(input.signer.operation,
            revision: prepared.profiles.revision, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(draft?.profiles.assignments, prepared.profiles.assignments)
        XCTAssertEqual(draft?.hasExactFileBindings, true)
        let signer = try await IdentitiesRepository(store: reopened, schema: fixture.schema).inspect(refreshed)
        XCTAssertEqual(signer.signingKey, fixture.signingKey)
        try await reopened.close()
    }

    func testCancellationFencesScopeConfigurationDeadlineAndTaskInterruption() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let service = try await fixture.services(mutation: true)
        let request = try fixture.acquisition()
        let prepared = try await service.prepareCertificate(request, name: .init(rawValue: "Checkpoint"), usage: .development)
        let scope = fixture.scope
        let team = try XCTUnwrap(scope.teamID)
        for (account, owner, session) in [(AccountID(rawValue: UUID()), team, UInt64(2)),
                                          (scope.accountID, AppleTeamID(rawValue: "OTHER-TEAM"), 2),
                                          (scope.accountID, team, 3)] {
            let other = try AccountTeamScope(installationID: scope.installationID, accountID: account,
                accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: session),
                teamID: owner, teamGeneration: .init(rawValue: 3))
            let stale = try IdentityAcquisition(operation: request.operation, scope: other,
                keyOwner: .team(.init(accountID: account, appleTeamID: owner)), deadline: request.deadline)
            try await refused(.staleGeneration) { _ = try await service.cancelCertificate(stale) }
        }
        let expired = try IdentityAcquisition(operation: request.operation, scope: scope,
            keyOwner: request.keyOwner, deadline: .init(instant: fixture.clock.now()))
        try await refused(.deadlineExceeded) { _ = try await service.cancelCertificate(expired) }
        let interrupted = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.cancelCertificate(request)
        }
        try await refused(.cancelled) { _ = try await interrupted.value }
        let before = try await fixture.app.readOnboardingCompletion()
        let after = try await fixture.app.writeOnboardingCompletion(!before.isComplete,
            expected: before.snapshotID, before: fixture.deadline)
        XCTAssertNotEqual(before.snapshotID, after.snapshotID)
        try await refused(.staleGeneration) { _ = try await service.cancelCertificate(request) }
        let fresh = try await fixture.services(mutation: true)
        guard case .recoveryRequired(let retained, nil) = try await fresh.reconcileCertificate(request) else {
            return XCTFail("Interrupted preparation must remain available to the owner")
        }
        XCTAssertEqual(retained, prepared)
        try await fixture.select(next: true)
        try await refused(.unavailable) { _ = try await fresh.cancelCertificate(request) }
        let persisted = try await fixture.lifecycle(request, in: fixture.store)
        XCTAssertEqual(persisted, prepared)
        XCTAssertTrue(fixture.wire.submissions.isEmpty)
    }

    func testInterruptedHandoffReconcilesOnlyWithProofOfNoDispatch() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let peer = CheckpointAcquisitionExchange(interruptBeforeClaim: true)
        let service = try await fixture.services(exchange: peer)
        let request = try fixture.acquisition()
        let prepared = try await service.prepareCertificate(request, name: .init(rawValue: "Checkpoint"), usage: .development)
        let dispatch = try await fixture.dispatch(prepared, exchange: peer)
        let task = Task { try await service.issueCertificate(prepared, dispatch: dispatch, request: request) }
        guard case .recoveryRequired(let held, let failure) = try await task.value else {
            return XCTFail("Interrupted handoff must remain recoverable")
        }
        XCTAssertEqual(held.state, .handoffAuthorized)
        XCTAssertEqual(failure?.code, .cancelled)
        let (_, effect) = try held.issuance(subject: request.scope, deadline: request.deadline)
        let claim = try await fixture.store.readPortalMutation(effect, schema: fixture.schema)
        XCTAssertNil(claim)
        guard case .declined(.refused, nil) = try await service.reconcileCertificate(request) else {
            return XCTFail("Expected M05 evidence of no dispatch")
        }
        let terminal = try await fixture.lifecycle(request, in: fixture.store)
        XCTAssertEqual(terminal.state, .refused)
        XCTAssertEqual(peer.submissions, 0)
    }

    func testCancellationDuringClaimAndAfterLostReplyPreservesTheExactAcquisition() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let peer = CheckpointAcquisitionExchange(interruptBeforeClaim: false)
        let service = try await fixture.services(exchange: peer)
        let request = try fixture.acquisition()
        let name = try PortalDisplayName(rawValue: "Checkpoint")
        let prepared = try await service.prepareCertificate(request, name: name, usage: .development)
        let dispatch = try await fixture.dispatch(prepared, exchange: peer)
        peer.afterClaim {
            let held = try await fixture.lifecycle(request, in: fixture.store)
            let (_, effect) = try held.issuance(subject: request.scope, deadline: request.deadline)
            let claim = try await fixture.store.readPortalMutation(effect, schema: fixture.schema)
            XCTAssertEqual(claim?.status, .claimed)
            guard case .recoveryRequired(let preserved, let error) = try await service.cancelCertificate(request) else {
                return XCTFail("Cancellation overtook a durable Portal claim")
            }
            XCTAssertEqual(preserved, held)
            XCTAssertEqual(error?.code, .unknownOutcome)
        }
        guard case .recoveryRequired(let uncertain, nil) = try await service.issueCertificate(prepared,
            dispatch: dispatch, request: request) else { return XCTFail("Lost reply must retain the operation") }
        XCTAssertEqual(uncertain.state, .outcomeUnknown)
        XCTAssertEqual(uncertain.acquisitionBinding?.dispatch, dispatch)
        guard case .recoveryRequired(let held, _) = try await service.cancelCertificate(request),
              case .recoveryRequired(let reconciled, _) = try await service.reconcileCertificate(request) else {
            return XCTFail("Unknown outcome cannot release or repeat issuance")
        }
        XCTAssertEqual(held, uncertain)
        XCTAssertEqual(reconciled, uncertain)
        try await refused(.staleGeneration) {
            _ = try await service.prepareCertificate(fixture.acquisition(), name: name, usage: .development)
        }
        let reopened = try await fixture.reopen()
        let persisted = try await fixture.lifecycle(request, in: reopened)
        XCTAssertEqual(persisted, uncertain)
        let (_, effect) = try persisted.issuance(subject: request.scope, deadline: request.deadline)
        let journal = try await reopened.readPortalMutation(effect, schema: fixture.schema)
        XCTAssertEqual(journal?.status, .unknown)
        XCTAssertEqual(journal?.claim.operation, request.operation)
        XCTAssertEqual(peer.submissions, 1)
        XCTAssertTrue(peer.observedClaim)
        try await reopened.close()
    }

    func testDeclinedRevocationAndLostReplyLeaveTheLastGoodProfileAndNeverResubmit() async throws {
        let fixture = try CheckpointSigningFixture(testClass: Self.self)
        addTeardownBlock { try await fixture.cleanup() }
        try await fixture.start()
        try await fixture.select()
        let identity = try await fixture.retainSigner()
        let profile = try await fixture.retainProfile()
        let refusing = try await fixture.services(mutation: true)
        let planned = try await refusing.plan(fixture.request(identity, profile: profile, using: refusing))
        guard case .prepared(let prepared) = try await fixture.acquire(planned, using: refusing) else {
            return XCTFail("Expected committed assignment")
        }
        let denied = try fixture.revocation(identity, using: refusing)
        try await refused(.userRejected) { _ = try await refusing.portal.revokeCertificate(denied, interaction: .foreground) }
        XCTAssertTrue(fixture.wire.submissions.isEmpty)

        let approving = try await fixture.services(approveIdentity: true, mutation: true)
        let request = try fixture.revocation(identity, using: approving)
        let uncertain = try await approving.portal.revokeCertificate(request, interaction: .foreground)
        XCTAssertEqual(uncertain.state, .unknown)
        XCTAssertEqual(uncertain.operation, request.operation)
        let observed = try await approving.portal.reconcileCertificateRevocation(request,
            resolution: .init(owner: fixture.scope, configurationRevision: request.configurationRevision, deadline: fixture.deadline))
        XCTAssertEqual(observed, uncertain)
        XCTAssertEqual(fixture.wire.submissions.count, 1)

        let reopened = try await fixture.reopen()
        let draft = try await fixture.profiles(in: reopened).historicalDraft(planned.signer.operation,
            revision: prepared.profiles.revision, scope: fixture.scope, deadline: fixture.deadline)
        XCTAssertEqual(draft?.profiles.assignments, prepared.profiles.assignments)
        XCTAssertEqual(fixture.wire.submissions.count, 1)
        try await reopened.close()
    }

    private func refused(_ code: FailureCode, _ work: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        do { try await work(); XCTFail("Expected typed refusal", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains(CheckpointSigningFixture.teamName), file: file, line: line)
        }
    }
}

private struct CheckpointSigningFixture: Sendable {
    static let teamName = "CHECKPOINT-PRIVATE-TEAM"
    let app: RecoveryStartupComposition
    let root: URL
    let binding: PrivateStore.ApplicationBinding
    let authentication: AppleAuthenticationAdapter
    let accounts: AccountsRepository
    let inputs = CheckpointSigningInputs()
    let clock = CheckpointSigningClock()
    let vault: ScopedVault
    let files: ProtectedFileStore
    let recipient: CheckpointSigningRecipient
    let wire = PortalFixtureWire()
    let deadline: MonotonicDeadline
    let scope: AccountTeamScope
    let keyGenerations: ContextGenerations
    let team: AccountTeamKey
    let identity = IdentityID(rawValue: UUID())
    let signingKey: SigningIdentityKey
    let leaf: Data
    let key: Data
    let target: BundleTarget
    let device: PortalDeviceIdentifier
    let digest: ByStoreDomain.SHA256Digest
    let profileID: ProfileID
    let resource = AppleResourceID(rawValue: "checkpoint-private-certificate")

    var store: PrivateStore { binding.store }
    var schema: StoreSchema { binding.schema }
    init(testClass: AnyClass) throws {
        #if os(macOS)
        let temporary = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.temporaryDirectory
        #else
        let temporary = FileManager.default.temporaryDirectory
        #endif
        root = temporary.resolvingSymlinksInPath().appendingPathComponent("BSTAPP0051-" + UUID().uuidString)
        let binding = try PrivateStore.applicationStartup(rootURL: root, clock: clock)
        self.binding = binding
        let installation = binding.installationID
        scope = try AccountTeamScope(installationID: installation, accountID: .init(rawValue: UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
            teamID: .init(rawValue: Self.teamName), teamGeneration: .init(rawValue: 3))
        keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        team = AccountTeamKey(accountID: scope.accountID, appleTeamID: try XCTUnwrap(scope.teamID))
        deadline = try .after(nanoseconds: 120_000_000_000, using: clock)
        let leases = ProtectedFileExportLeaseRegistry(clock: clock)
        let vault = try ScopedVault(keychain: CheckpointSigningKeychain(), clock: clock, exportLeaseAccess: leases)
        self.vault = vault
        let assets = Bundle(for: testClass)
        leaf = try Data(contentsOf: XCTUnwrap(assets.url(forResource: "synthetic-cert", withExtension: "der")))
        key = try Data(contentsOf: XCTUnwrap(assets.url(forResource: "synthetic-key", withExtension: "pk8")))
        digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: CheckpointProfileSource.cms)))
        profileID = ProfileID(digest: digest)
        let fingerprint = try ByStoreDomain.SHA256Digest(hex: "ec69976a1ded69a21c5d65ea721688efd6ec67c949f8255fedf2bfb4799bf90b")
        signingKey = SigningIdentityKey(certificateID: .init(digest: try .init(bytes: Data(SHA256.hash(data: leaf)))),
            keyID: .init(rawValue: UUID()), publicKeyFingerprint: .init(digest: fingerprint), accountTeam: team)
        target = try BundleTarget(path: .init(rawValue: "Payload/Fixture.app"), kind: .application, parentPath: nil,
            originalBundleID: .init(rawValue: "org.example.checkpoint"), effectiveBundleID: .init(rawValue: "org.example.checkpoint"),
            entitlements: .init(entries: []))
        device = try PortalDeviceIdentifier(rawValue: "CHECKPOINT-PRIVATE-DEVICE")
        let recipient = CheckpointSigningRecipient(binding: .init(rootID: installation.rawValue, destination: .documentPicker,
            recipientID: UUID(), scope: scope.scope, generations: keyGenerations, deadline: deadline))
        self.recipient = recipient
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("Files"), installationID: installation,
            sourceAccess: CheckpointProfileSource(), identityRecipient: recipient, exportLeases: leases, clock: clock)
        self.files = files
        app = try RecoveryStartupComposition(clock: clock, makeStore: { binding }, makeVault: { _ in vault },
            makeFiles: { _, _ in files }, checkProtection: { true })
        let accounts = AccountsRepository(store: binding.store, schema: binding.schema, clock: clock)
        self.accounts = accounts
        let proof = ScopedGSAProofAdapter(vault: inputs, current: { _ in throw CocoaError(.featureUnsupported) },
            clock: clock, makeClient: { nil }, derivePassword: { _, _ in nil })
        authentication = AppleAuthenticationAdapter(proof: proof, exchange: CheckpointCredentialExchange(),
            vault: vault, store: binding.store, accounts: accounts, realm: .init(rawValue: "fixture-realm"),
            clock: clock, wallTime: { Date() }, currentProvider: { _ in throw CocoaError(.featureUnsupported) })
        let certificate = leaf.base64EncodedString()
        let id = resource.rawValue, udid = device.rawValue
        wire.respond { request in
            switch request.url.lastPathComponent {
            case "certificates":
                .json(#"{"data":[{"id":"\#(id)","type":"certificates","attributes":{"certificateContent":"\#(certificate)","status":"FIXTURE-ACTIVE"}}]}"#)
            case "listDevices.action":
                .json(#"{"resultCode":0,"devices":[{"deviceId":"fixture-device","deviceNumber":"\#(udid)","name":"Fixture","status":"FIXTURE-ENABLED"}]}"#)
            default:
                .interrupted
            }
        }
    }

    func start() async throws {
        _ = try await app.observe(.init(sceneReason: .processStart, pendingAction: nil))
    }

    func select(next: Bool = false) async throws {
        let generation: UInt64 = next ? 2 : 1
        let teamID = AppleTeamID(rawValue: next ? "CHECKPOINT-NEXT-TEAM" : Self.teamName)
        let selected = try AccountTeamScope(installationID: scope.installationID, accountID: scope.accountID,
            accountGeneration: .init(rawValue: generation), sessionGeneration: .init(rawValue: generation + 1),
            teamID: teamID, teamGeneration: .init(rawValue: generation + 2))
        let identity = try PST0001StoreFixture.verifiedIdentity()
        let membership = try TeamMembershipSnapshot(reference: .init(membershipID: .init(rawValue: UUID()),
            accountTeam: .init(accountID: scope.accountID, appleTeamID: teamID), revision: .init(rawValue: 1)), displayName: "Controlled team",
            kind: .organization, program: .paid, fetchedAt: Date())
        let account = try AccountRecord(reference: .init(accountID: selected.accountID, revision: .init(rawValue: generation),
            generation: .init(rawValue: generation)), installationID: selected.installationID,
            emailLocator: .init(rawValue: "checkpoint@example.invalid"),
            displayName: nil, verifiedIdentity: identity, status: .verified, selectedMembership: membership.reference,
            credentialReference: nil)
        let token = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: selected.installationID, accountID: selected.accountID),
            generations: .init(account: selected.generations.account, session: selected.generations.session),
            protectionClass: .accountCredential)
        let session = try AuthenticationSessionRecord(reference: .init(sessionID: .init(rawValue: UUID()),
            accountID: selected.accountID, accountGeneration: .init(rawValue: generation),
            sessionGeneration: .init(rawValue: generation + 1),
            providerPolicy: .init(providerID: .init(rawValue: "checkpoint-fixture"), revision: .init(rawValue: 1))),
            verifiedIdentity: identity, credentialReference: token, installationID: selected.installationID,
            acquiredAt: Date(), lastAcceptedAt: nil, expiryEvidence: .unknown)
        let batch = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: operation(), scope: selected.scope,
            generations: selected.generations, deadline: deadline,
            mutations: [.upsert(.account(account)), .upsert(.session(session)), .upsert(.teamMembership(membership))])
        _ = try await accounts.commitAuthenticatedSession(batch,
            expectedRevision: store.revision(for: selected.scope, generations: selected.generations),
            proposed: .init(scope: selected.scope, generations: selected.generations, ownerRevision: generation),
            scope: selected) { session }
        if !next {
            let owners = try CheckpointGenerationOwners(installation: selected.installationID)
            try await owners.establishDevice(in: binding, clock: clock)
        }
    }

    func services(program: AppleDeveloperProgram = .paid, status: CertificateRevocationStatus = .good,
                  enabledDevice: Bool = true, approveIdentity: Bool = false, mutation: Bool = false,
                  exchange: (any PortalMutationExchange)? = nil) async throws
        -> SigningIdentityComposition {
        let config = try SettingScope(installationID: scope.installationID)
        let registry = try await app.providerRegistryOwners()
        let revision = try await registry.configuration.snapshot(config).revision
        let admission = mutation || exchange != nil ? ScopedPortalMutationAdmission(store: store, schema: schema,
            configurationScope: config, exchange: exchange ?? CheckpointUnqualifiedMutationExchange(),
            fence: accounts, clock: clock) : nil
        let adapter = SideSignPortalAdapter(transport: wire, readAuthority: { lease in
            guard try await authentication.sessionLease(scope, purpose: lease.purpose) == lease else {
                throw PortalTransportFailure.make(.staleGeneration, scope: scope.scope)
            }
            return PortalReadAuthority(lease: lease, configuration: revision, program: program)
        }, clock: clock, recordID: { _ in .init(rawValue: UUID()) },
            responseProfile: PortalCertificateResponseProfile(route: .developerPortal,
                statuses: ["FIXTURE-ACTIVE": .active]) { _, _ in .unknown },
            enabledDeviceStatus: { status, program in enabledDevice && status == "FIXTURE-ENABLED" && program == .paid },
            mutationAdmission: admission)
        let registration = SigningIdentityOwnerRegistration(portal: .init(authentication: authentication,
            configurationScope: config, transport: adapter.applicationTransport, revocations: nil),
            decisions: CheckpointSigningDecision(approve: approveIdentity), inputs: inputs)
        return try await app.signingIdentityServices(for: scope, registration: registration,
            evaluator: CheckpointCertificateStatus(status: status))
    }

    func retainSigner(storeKey: Bool = true) async throws -> IdentityReference {
        let op = operation()
        let namespace = VaultNamespaceBinding.signingKeyFingerprint(signingKey.publicKeyFingerprint)
        let inputID = UUID()
        let reference = try await vault.prepareDecodedIdentityReference(inputID: inputID, purpose: .signingKey, namespace: namespace,
            operation: op, scope: scope.scope, generations: keyGenerations, deadline: deadline)
        if storeKey {
            let result = try await vault.storeDecodedIdentityMaterial(key, inputID: inputID, purpose: .signingKey, namespace: namespace,
                operation: op, scope: scope.scope, generations: keyGenerations, deadline: deadline)
            guard case .stored(let stored) = result.outcome, stored == reference else { throw CocoaError(.fileWriteUnknown) }
        }
        let material = try IdentityCertificateMaterialBundle(certificateID: signingKey.certificateID, leafDER: leaf, issuerDER: nil)
        let cert = try await vault.storeDecodedIdentityMaterial(material.encodedForVault(), inputID: UUID(),
            purpose: .identityCertificateMaterial, namespace: nil, operation: op,
            scope: scope.scope, generations: keyGenerations, deadline: deadline)
        guard case .stored(let certificate) = cert.outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        let metadata = try CertificateMetadata(certificateID: signingKey.certificateID,
            publicKeyFingerprint: signingKey.publicKeyFingerprint, subject: nil, issuer: nil, teamClaim: team,
            remoteCertificateID: resource, validity: .init(notBefore: Date(timeIntervalSince1970: 1_797_355_265),
                notAfter: Date(timeIntervalSince1970: 1_828_891_265)), issuerTrust: .trusted,
            revocation: .init(status: .unknown, evidenceLevel: nil, observedAt: nil))
        let report = try IdentityReport(identityID: identity, signingKey: signingKey, keyOwner: .team(team),
            scope: scope.scope, generations: keyGenerations, revision: .init(rawValue: 1), lifecycleStatus: .active,
            keyAvailability: .available, keyCorrespondence: .verified, certificate: metadata,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: Date())
        let owner = IdentitiesRepository(store: store, schema: schema, certificateVault: vault)
        _ = try await owner.save(.init(identity: report, keyReference: reference, certificateMaterialReference: certificate),
            batchID: UUID(), operation: op, expectedStoreRevision: store.revision(for: scope.scope, generations: keyGenerations),
            expectedIdentityRevision: nil, deadline: deadline)
        let page = try await owner.enumerate(.init(scope: scope.scope, generations: keyGenerations))
        return try XCTUnwrap(page.entries.first)
    }

    func retainProfile() async throws -> ProfileID {
        let op = operation()
        let bytes = UInt64(CheckpointProfileSource.cms.count)
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("profile")),
            byteCount: bytes, storageReferenceID: UUID())
        let stage = try ProtectedFileStage(id: UUID(), source: .artifact(artifact), operation: op, scope: scope.scope,
            generations: scope.generations, digest: digest, byteCount: bytes, deadline: deadline)
        let grant = try FileScope(rootID: scope.installationID.rawValue, owner: .provisioning, operation: op,
            scope: scope.scope, generations: scope.generations, allowedActions: [.write, .rename], deadline: deadline)
        guard case .staged(let file) = try await files.files(.stage(stage), authorization: grant).outcome,
              case .promoted(let retained) = try await files.files(.promote(file, expectedRevision: file.revision),
                                                                  authorization: grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        let date = Date()
        let profile = try ProvisioningProfile(profileID: profileID, profileUUID: UUID(), accountTeam: team,
            bundlePattern: .exact(target.effectiveBundleID), createdAt: date.addingTimeInterval(-60),
            expiresAt: date.addingTimeInterval(600), certificateIDs: [signingKey.certificateID],
            deviceIdentifiers: [device], appGroups: [], capabilities: [], entitlements: .init(entries: []),
            signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: date))
        let input = try ProfileInput(referenceID: UUID(), expectedDigest: profileID, scope: scope, operation: op, deadline: deadline)
        _ = try await profiles(in: store).retain(.init(input: input, target: target, profile: profile, at: clock.now()),
            file: retained, batchID: UUID(), expected: revision(), deadline: deadline)
        return profileID
    }

    func profiles(in store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: files, rootID: scope.installationID.rawValue, clock: clock)
    }

    func request(_ reference: IdentityReference, profile: ProfileID,
                 using composition: SigningIdentityComposition) throws -> SigningIdentityComposition.Request {
        let op = operation()
        let context = try FrozenContext(operationID: op.operationID, scope: scope.scope,
            configurationRevision: composition.portal.configuration.revision,
            generations: scope.generations, deadline: .init(instant: Date().addingTimeInterval(120)),
            interactionPolicy: .foreground, planDigests: .init(artifact: .init(digest: digest), profile: .init(digest: digest)))
        let signer = try CertificateReuse.Request(retained: reference, signingKey: signingKey,
            expectedPortalResource: resource, owner: scope, operation: op, context: context,
            policy: .init(use: .appleService, requiresTrustedIssuer: true, requiresPositiveRevocationEvidence: true,
                maximumRevocationEvidenceAgeSeconds: 300), deadline: deadline)
        return try .init(signer: signer, certificatePage: .init(), devicePage: .init(), device: device,
            targets: [target], overrides: [], retained: [target.path: profile])
    }

    func acquire(_ planned: SigningIdentityComposition.Planned, using composition: SigningIdentityComposition) async throws
        -> MainAndExtensionProfiles.Result {
        let signer = planned.signer
        let operation = try OperationPlan(kind: .install, context: signer.context, requestID: XCTUnwrap(signer.operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let artifactID = ArtifactID(digest: .init(digest: digest), kind: .init("ipa"))
        let artifact = try ArtifactRef(id: artifactID, byteCount: 1, storageReferenceID: UUID())
        let node = try ManifestTarget(path: target.path, kind: .mainApplication, parentPath: nil,
            originalBundleID: target.originalBundleID, executablePath: .init(rawValue: target.path.rawValue + "/Fixture"),
            executableDigest: digest, infoPlistDigest: digest, byteCount: 1)
        let manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifactID, revision: 1,
            originalMainBundleID: target.originalBundleID, targets: [node], platform: .init("ios"), expandedByteCount: 1)
        let stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: signer.operation,
            context: signer.context, deadline: deadline, stageRevision: 1, issuedAt: clock.now())
        let registry = try await app.providerRegistryOwners()
        let settings = try await M08Settings.loadGlobalConfiguration(from: registry.configuration,
            expectedScope: registry.scope, expectedRevision: signer.context.configurationRevision)
        let rule = try AppExtensionPolicy(stage: stage, manifest: manifest, configuration: .init(configuration: settings),
            context: signer.context, at: clock.now())
        let targets = try rule.resolve(stage: stage, context: signer.context, revision: 1, at: clock.now())
        return try await composition.acquire(planned, operation: operation, targets: .customized(targets, stage: stage),
            expected: revision(), batchID: UUID())
    }

    func revision() async throws -> StoreRevision {
        try await store.revision(for: scope.scope, generations: scope.generations)
    }

    func acquisition() throws -> IdentityAcquisition {
        try IdentityAcquisition(operation: operation(), scope: scope, keyOwner: .team(team), deadline: deadline)
    }

    func lifecycle(_ request: IdentityAcquisition, in store: PrivateStore) async throws -> IdentityLifecycleRecord {
        let row = try await store.readHistorical(owner: .identities, key: .identityLifecycle(request.operation),
            scope: request.scope.scope, generations: keyGenerations)
        guard case .identityLifecycle(let record) = try row?.valueForCurrentWork() else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }

    func dispatch(_ record: IdentityLifecycleRecord, exchange: CheckpointAcquisitionExchange) async throws -> CertificateAcquisitionDispatch {
        let bound = try XCTUnwrap(record.acquisitionBinding)
        let prepared = try bound.request()
        let key = try PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: bound.fingerprint.digest.hex)
        let id = EffectID(UUID())
        let mutation = try await authentication.sessionLease(scope, purpose: .portalMutation)
        let authority = PortalReadAuthority(lease: mutation, configuration: bound.configurationRevision, program: .paid)
        let command = try PortalCommand(scope: scope, operation: record.operation, effectID: id,
            mutation: .submitCertificateCSR(key: key, request: prepared), preconditions: [.init(key: key, expectedRevision: nil)],
            expectedPriorStateDigest: bound.csrDigest, desiredStateDigest: bound.csrDigest, observedPolicy: .create)
        let version = OperationPlanVersion(revision: 1, digest: bound.csrDigest)
        let effect = EffectIntent(operationID: record.operation.operationID, effectID: id, attemptID: record.operation.attemptID,
            planVersion: version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
            subjectIDs: [.team(key.accountTeam), key.evidenceSubject], desiredDigest: bound.csrDigest,
            priorDigest: bound.csrDigest, deadline: deadline, requiresObservation: true)
        let observed = try await exchange.inspect(command, effect: effect, authority: authority)
        let submission = try SideSignPortalMutations.request(for: command, effect: effect, authority: authority,
                                                            facts: observed.facts, now: clock.now())
        return try CertificateAcquisitionDispatch(effectID: id, priorDigest: observed.digest(submission: submission, command: command),
                                                   version: version)
    }

    func revocation(_ reference: IdentityReference, using composition: SigningIdentityComposition) throws
        -> IdentityCertificateRevocationRequest {
        let op = operation()
        let intent = EffectIntent(operationID: op.operationID, effectID: .init(rawValue: UUID()), attemptID: op.attemptID,
            planVersion: .init(revision: 1, digest: digest), kind: .portalMutation, scope: scope.scope, generations: scope.generations,
            subjectIDs: [.team(team), .certificate(signingKey.certificateID)], desiredDigest: digest, priorDigest: digest,
            deadline: deadline, requiresObservation: true)
        return try IdentityCertificateRevocationRequest(identity: reference, certificateID: signingKey.certificateID,
            resource: .init(accountTeam: team, kind: .certificate, resourceID: resource.rawValue), owner: scope,
            configurationScope: .init(installationID: scope.installationID),
            configurationRevision: composition.portal.configuration.revision, intent: intent)
    }

    func reopen() async throws -> PrivateStore {
        try await store.close()
        let reopened = try PrivateStore.applicationStartup(rootURL: root, clock: clock)
        XCTAssertEqual(reopened.installationID, binding.installationID)
        _ = try await reopened.store.open(reopened.schema)
        return reopened.store
    }

    func cleanup() async throws {
        try await store.close()
        try FileManager.default.removeItem(at: root)
    }

    func input(_ purpose: ProtectedValuePurpose, operation: OperationIdentity, contents: Data) -> SecretInput {
        let input = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities, purpose: purpose,
            operation: operation, scope: scope.scope, generations: keyGenerations, deadline: deadline)
        inputs.insert(contents, input: input)
        return input
    }

    func operation() -> OperationIdentity {
        OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }
}

private final class CheckpointSigningRecipient: ProtectedIdentityRecipient, @unchecked Sendable {
    let binding: ProtectedIdentityRecipientBinding
    private let lock = NSLock()
    private var container: Data?
    var output: Data? { lock.withLock { container } }

    init(binding: ProtectedIdentityRecipientBinding) { self.binding = binding }

    func deliver(_ bytes: UnsafeRawBufferPointer, request: IdentityProtectedDestinationRequest) throws -> ProtectedIdentityDelivery {
        guard request.recipientID == binding.recipientID, request.identity.scope == binding.scope,
              request.identity.generations == binding.generations, request.destination == binding.destination,
              request.purpose == .portableExport else { throw CocoaError(.fileWriteNoPermission) }
        return try lock.withLock {
            guard container == nil else { throw CocoaError(.fileWriteFileExists) }
            container = Data(bytes)
            return .confirmed
        }
    }
}

private struct CheckpointSigningDecision: DecisionPort {
    let approve: Bool

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        guard interaction == .foreground else { throw CocoaError(.featureUnsupported) }
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: approve ? .approve : .reject)
    }

    func request(_ prompt: IdentityExportabilityConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await request(prompt.request, interaction: interaction)
    }

    func request(_ prompt: IdentityExportConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await request(prompt.request, interaction: interaction)
    }

    func request(_ prompt: IdentityCertificateRevocationPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await request(prompt.request, interaction: interaction)
    }
}

/// Only the wire boundary is controlled. M05 admits the exact claim and M17 persists it.
private final class CheckpointAcquisitionExchange: PortalMutationExchange, @unchecked Sendable {
    private let lock = NSLock()
    private let interruptBeforeClaim: Bool
    private var sent = 0
    private var observed = false
    private var observation: (@Sendable () async throws -> Void)?
    var submissions: Int { lock.withLock { sent } }
    var observedClaim: Bool { lock.withLock { observed } }

    init(interruptBeforeClaim: Bool) { self.interruptBeforeClaim = interruptBeforeClaim }

    func afterClaim(_ observe: @escaping @Sendable () async throws -> Void) {
        lock.withLock { observation = observe }
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let now = CheckpointSigningClock().now()
        let date = Date()
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "certificate.limit"),
            observedValue: 0, limit: 1, evidenceLevel: .independentlyObserved, observedAt: date)
        return PortalMutationObservation(authority: authority, route: .issueDevelopmentCertificate,
            snapshot: try PortalRevisionSnapshot(scope: command.scope,
                resources: command.resourceKeys.map { .init(key: $0, state: .absent) }, observedAt: date),
            facts: SideSignPortalMutationFacts(resources: [:], appGroupMembership: nil), quota: quota,
            dependentKeys: [], naturalKeyAbsent: true, requestID: RequestID(UUID()), started: now, completed: now)
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        XCTAssertEqual(disclosure.route, .issueDevelopmentCertificate)
        return try await CheckpointSigningDecision(approve: true).request(disclosure.decision, interaction: .foreground)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        if interruptBeforeClaim { withUnsafeCurrentTask { $0?.cancel() } }
        return PortalMutationSubmission(requestID: request.id) {
            let check = self.lock.withLock {
                self.sent += 1
                defer { self.observation = nil }
                return self.observation
            }
            return PortalMutationResponse {
                if let check {
                    try await check()
                    self.lock.withLock { self.observed = true }
                }
                throw PortalTransportFailure.make(.transportFailure)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest,
                command: PortalCommand, prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        throw PortalTransportFailure.make(.unavailable)
    }
}

private struct CheckpointUnqualifiedMutationExchange: PortalMutationExchange {
    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        throw PortalTransportFailure.make(.unavailable)
    }
    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        throw PortalTransportFailure.make(.unavailable)
    }
    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        throw PortalTransportFailure.make(.unavailable)
    }
    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest,
                command: PortalCommand, prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        throw PortalTransportFailure.make(.unavailable)
    }
}

private struct CheckpointSigningClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private final class CheckpointSigningInputs: VaultSecretInputAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [SecretInput: Data] = [:]
    func insert(_ data: Data, input: SecretInput) { lock.withLock { contents[input] = data } }

    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        guard authorization.operation == input.operation, authorization.scope == input.scope,
              authorization.generations == input.generations, authorization.allowedPurposes.contains(input.purpose),
              !input.deadline.isExpired(at: now), var bytes = lock.withLock({ contents.removeValue(forKey: input) }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        try bytes.withUnsafeBytes { try body($0, .init(issuer: input.issuer)) }
    }
}

private struct CheckpointCredentialExchange: AppleCredentialExchange {
    func begin(_ publicKey: Data, profiles: [ScopedGSAProofAdapter.PasswordProfile],
               input: LoginInput, lease: AnisetteLease) async throws -> ScopedGSAProofAdapter.ServerChallenge {
        throw CocoaError(.featureUnsupported)
    }
    func complete(_ clientProof: Data, input: LoginInput, lease: AnisetteLease) async throws -> Data {
        throw CocoaError(.featureUnsupported)
    }
    func resolve(_ verified: ScopedGSAProofAdapter.VerifiedSession, input: LoginInput,
                 lease: AnisetteLease) async throws -> AppleAuthenticationAdapter.Response {
        throw CocoaError(.featureUnsupported)
    }
    func provision(_ reply: AppleAuthenticationAdapter.Reply, input: LoginInput,
                   lease: AnisetteLease) async throws -> [TeamMembershipSnapshot] {
        throw CocoaError(.featureUnsupported)
    }
    func discard(operation: OperationIdentity, scope: AccountTeamScope) async {}
}

private final class CheckpointSigningKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "org.bystore.tests.BSTAPP0051")
    private let lock = NSLock()
    private var items: [String: ScopedVaultKeychainRecord] = [:]

    func launchPresenceStatus() -> OSStatus { lock.withLock { items.isEmpty ? errSecItemNotFound : errSecSuccess } }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard items[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            items[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            return .status(errSecSuccess)
        }
    }
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard let item = items[account] else { return .failure(errSecItemNotFound) }
            return .success(.init(metadata: item.metadata, secret: includeSecret ? item.secret : nil, attributes: item.attributes))
        }
    }
    func delete(account: String) -> OSStatus {
        lock.withLock { items.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess }
    }
}

private struct CheckpointProfileSource: ProtectedFileSourceAccess {
    // Controlled verifier evidence exercises persisted binding and target validation.
    // Real Portal CMS and device qualification are separate gates.
    static let cms = Data("checkpoint profile payload".utf8)

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, artifact.byteCount == UInt64(Self.cms.count),
              authorization.owner == .provisioning else { throw CocoaError(.fileReadNoPermission) }
        try Self.cms.withUnsafeBytes(body)
    }
}

private struct CheckpointCertificateStatus: CertificateStatusEvaluationPort {
    let status: CertificateRevocationStatus

    func evaluateCertificateStatus(_ request: CertificateStatusEvaluationRequest) async throws -> CertificateStatusEvidence {
        let good = status == .good
        return try CertificateStatusEvidence(identity: request.material.identity, certificateID: request.material.certificateID,
            status: status, evidenceLevel: good ? .cryptographicallyVerified : nil, observedAt: good ? request.requestedAt : nil,
            platformValidUntil: good ? request.requestedAt.addingTimeInterval(300) : nil,
            nextAction: good ? nil : .retryWhenAvailable)
    }
}
