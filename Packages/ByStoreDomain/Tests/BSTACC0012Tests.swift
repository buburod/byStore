import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTACC0012Tests: XCTestCase {
    func testAccountIdentityAndSnapshotAreTypedTokenFreeAndDeterministic() throws {
        let fixture = try Fixture()
        let first = try fixture.teamMembership(id: 31, team: 32)
        let second = try fixture.teamMembership(id: 33, team: 34)
        let record = try fixture.accountRecord(
            status: .verified,
            credentialReference: fixture.accountCredentialReference()
        )
        let snapshot = try record.snapshot(memberships: [second, first])

        XCTAssertEqual(snapshot.memberships.map(\.reference.membershipID), [first.reference.membershipID, second.reference.membershipID])
        XCTAssertEqual(snapshot.reference, record.reference)
        XCTAssertNil(Mirror(reflecting: snapshot).children.first { $0.label == "credentialReference" })
        XCTAssertFalse(snapshot.description.contains(fixture.email.rawValue))
        XCTAssertFalse(record.debugDescription.contains(fixture.email.rawValue))
        XCTAssertNotEqual(
            AccountID(rawValue: Fixture.uuid(1)),
            AccountID(rawValue: Fixture.uuid(2))
        )
        requireSendable(AccountSnapshot.self)
        requireSendable(AccountsPort.self)
    }

    func testAccountTeamScopePairsOwnerAndGenerationAndRejectsCrossAccountReuse() throws {
        let fixture = try Fixture()
        let accountScope = try fixture.accountScope()
        let teamScope = try fixture.teamScope()
        XCTAssertEqual(accountScope.accountID, fixture.accountID)
        XCTAssertEqual(teamScope.teamID, fixture.teamID)
        XCTAssertNoThrow(try teamScope.validate(
            scope: teamScope.scope,
            generations: teamScope.generations
        ))

        let otherAccount = AccountID(rawValue: Fixture.uuid(40))
        let otherScope = try fixture.accountTeamScope(account: otherAccount)
        XCTAssertThrowsError(try teamScope.validate(
            scope: otherScope.scope,
            generations: otherScope.generations
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try AccountTeamScope(
            installationID: fixture.installationID,
            accountID: fixture.accountID,
            accountGeneration: fixture.accountGeneration,
            teamID: fixture.teamID
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertFalse(teamScope.description.contains(fixture.accountID.rawValue.uuidString))
    }

    func testAccountSnapshotRejectsForeignDuplicateAndUnselectedMemberships() throws {
        let fixture = try Fixture()
        let own = try fixture.teamMembership(id: 50, team: 51)
        let foreign = try fixture.teamMembership(id: 52, team: 53, account: AccountID(rawValue: Fixture.uuid(54)))
        let reference = fixture.accountReference()

        XCTAssertThrowsError(try AccountSnapshot(
            reference: reference,
            emailLocator: fixture.email,
            displayName: nil,
            verifiedIdentity: fixture.verifiedIdentity,
            status: .verified,
            selectedMembership: nil,
            memberships: [own, foreign]
        ))
        XCTAssertThrowsError(try AccountSnapshot(
            reference: reference,
            emailLocator: fixture.email,
            displayName: nil,
            verifiedIdentity: nil,
            status: .verified,
            selectedMembership: nil,
            memberships: []
        ))
        XCTAssertThrowsError(try AccountSnapshot(
            reference: reference,
            emailLocator: fixture.email,
            displayName: nil,
            verifiedIdentity: fixture.verifiedIdentity,
            status: .verified,
            selectedMembership: own.reference,
            memberships: []
        ))
        XCTAssertThrowsError(try AccountSnapshot(
            reference: reference,
            emailLocator: fixture.email,
            displayName: nil,
            verifiedIdentity: fixture.verifiedIdentity,
            status: .verified,
            selectedMembership: own.reference,
            memberships: [own, own]
        ))
        XCTAssertThrowsError(try AccountSnapshot(
            reference: reference,
            emailLocator: fixture.email,
            displayName: nil,
            verifiedIdentity: fixture.verifiedIdentity,
            status: .unverified,
            selectedMembership: nil,
            memberships: []
        ))
    }

    func testAccountRecordRejectsCredentialReferencesFromOtherOwnersAccountsOrGenerations() throws {
        let fixture = try Fixture()
        let otherAccount = AccountID(rawValue: Fixture.uuid(41))
        let foreignAccountReference = fixture.accountCredentialReference(account: otherAccount)
        XCTAssertThrowsError(try fixture.accountRecord(
            status: .verified,
            credentialReference: foreignAccountReference
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let staleGenerationReference = fixture.accountCredentialReference(
            generations: ContextGenerations(account: AccountGeneration(rawValue: 99))
        )
        XCTAssertThrowsError(try fixture.accountRecord(
            status: .verified,
            credentialReference: staleGenerationReference
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let scope = try fixture.accountScope()
        let foreignOwnerReference = SecretRef(
            id: Fixture.uuid(42),
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: scope.scope,
            generations: scope.generations,
            protectionClass: .transferMaterial
        )
        XCTAssertThrowsError(try fixture.accountRecord(
            status: .verified,
            credentialReference: foreignOwnerReference
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testLoginInputBindsConsumeOnceCredentialToExactAttemptScopeAndDeadline() throws {
        let fixture = try Fixture()
        let input = fixture.loginInput()
        XCTAssertNoThrow(try input.validate(at: fixture.now))

        let wrongAttempt = fixture.loginInput(operation: fixture.otherAttempt)
        XCTAssertThrowsError(try wrongAttempt.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongOwner = fixture.loginInput(password: fixture.secretInput(
            purpose: .accountCredential,
            consumer: .anisette
        ))
        XCTAssertThrowsError(try wrongOwner.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongGeneration = fixture.loginInput(password: fixture.secretInput(
            purpose: .accountCredential,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 99))
        ))
        XCTAssertThrowsError(try wrongGeneration.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let expired = fixture.loginInput(deadline: MonotonicDeadline(instant: fixture.now))
        XCTAssertThrowsError(try expired.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let overlongSecret = fixture.loginInput(password: fixture.secretInput(
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 500))
        ))
        XCTAssertThrowsError(try overlongSecret.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertFalse(input.description.contains(fixture.email.rawValue))
        XCTAssertFalse(input.debugDescription.contains(Fixture.secretMarker))
    }

    func testLoginLocatorPreservesExactInputAndRejectsMalformedValues() throws {
        let mixedCase = try AccountEmailLocator(rawValue: "Case.Sensitive+tag@Example.test")
        XCTAssertEqual(mixedCase.rawValue, "Case.Sensitive+tag@Example.test")
        XCTAssertFalse(mixedCase.description.contains(mixedCase.rawValue))
        XCTAssertThrowsError(try AccountEmailLocator(rawValue: ""))
        XCTAssertThrowsError(try AccountEmailLocator(rawValue: "not-an-email"))
        XCTAssertThrowsError(try AccountEmailLocator(rawValue: "a b@example.test"))
        XCTAssertThrowsError(try AccountEmailLocator(rawValue: "a@@example.test"))
    }

    func testChallengeAnswerMustMatchTheLiveAttemptAndExpireInclusively() throws {
        let fixture = try Fixture()
        let challenge = fixture.challenge()
        let answer = fixture.secretInput(purpose: .accountChallenge)
        XCTAssertNoThrow(try challenge.validate(answer: answer, at: fixture.now))

        let stale = fixture.challenge(operation: fixture.otherAttempt)
        XCTAssertThrowsError(try stale.validate(answer: answer, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try challenge.validate(
            answer: fixture.secretInput(purpose: .providerChallenge),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try challenge.validate(
            answer: answer,
            at: MonotonicInstant(uptimeNanoseconds: 200)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try challenge.validate(
            answer: fixture.secretInput(
                purpose: .accountChallenge,
                deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 201))
            ),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertFalse(challenge.debugDescription.contains(challenge.rawValue.uuidString))
    }

    func testOwnerChallengeProgressBindsAttemptScopeAndPositiveRevision() throws {
        let fixture = try Fixture()
        let challenge = fixture.challenge()
        let update = try AccountChallengeProgress(
            operation: challenge.operation,
            scope: challenge.scope,
            revision: 1,
            progress: .waiting(challenge)
        )
        XCTAssertEqual(update.revision, 1)
        XCTAssertEqual(update.operation, challenge.operation)
        XCTAssertEqual(update.scope, challenge.scope)
        XCTAssertFalse(update.description.contains(challenge.rawValue.uuidString))
        XCTAssertEqual(update.debugDescription, update.description)
        requireSendable(AccountChallengeProgress.self)

        XCTAssertThrowsError(try AccountChallengeProgress(
            operation: challenge.operation,
            scope: challenge.scope,
            revision: 0,
            progress: .waiting(challenge)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let otherScope = try fixture.accountTeamScope(account: AccountID(rawValue: Fixture.uuid(60)))
        XCTAssertThrowsError(try AccountChallengeProgress(
            operation: challenge.operation,
            scope: otherScope,
            revision: 2,
            progress: .waiting(challenge)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testSessionLeaseSeparatesAccountSessionAndTeamScopeAndPurpose() throws {
        let fixture = try Fixture()
        let lease = try fixture.sessionLease()
        let teamScope = try fixture.teamScope()
        XCTAssertNoThrow(try lease.validate(scope: teamScope, purpose: .portalRead, at: fixture.now))
        XCTAssertThrowsError(try lease.validate(scope: teamScope, purpose: .portalMutation, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let otherAccount = try fixture.accountTeamScope(account: AccountID(rawValue: Fixture.uuid(60)))
        XCTAssertThrowsError(try lease.validate(scope: otherAccount, purpose: .portalRead, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try lease.validate(
            scope: teamScope,
            purpose: .portalRead,
            at: MonotonicInstant(uptimeNanoseconds: 200)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let sessionRecord = try AuthenticationSessionRecord(
            reference: fixture.sessionReference(),
            verifiedIdentity: fixture.verifiedIdentity,
            credentialReference: fixture.sessionCredentialReference(),
            installationID: fixture.installationID,
            acquiredAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastAcceptedAt: Date(timeIntervalSince1970: 1_700_000_100),
            expiryEvidence: .unknown
        )
        XCTAssertEqual(sessionRecord.expiryEvidence, .unknown)
        XCTAssertFalse(sessionRecord.debugDescription.contains(sessionRecord.credentialReference.id.uuidString))

        let wrongSessionReference = SecretRef(
            id: Fixture.uuid(61),
            owner: .accounts,
            purpose: .accountCredential,
            scope: try Scope(installationID: fixture.installationID, accountID: fixture.accountID),
            generations: ContextGenerations(
                account: fixture.accountGeneration,
                session: SessionGeneration(rawValue: 99)
            ),
            protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try SessionLease(
            leaseID: Fixture.uuid(62),
            reference: fixture.sessionReference(),
            scope: teamScope,
            purpose: .portalRead,
            credentialReference: wrongSessionReference,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200)),
            issuedAt: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertFalse(lease.description.contains(lease.credentialReference.id.uuidString))
        requireSendable(SessionLease.self)
    }

    func testRestoreStatusIsTypedAndDoesNotExposeSessionCredentials() throws {
        let fixture = try Fixture()
        let reference = fixture.sessionReference()
        let lease = try fixture.sessionLease()
        let statuses: [SessionStatus] = [
            .storedUnverified(reference),
            .liveAccepted(lease),
            .expired(reference),
            .invalidated(reference),
            .locked(reference)
        ]
        XCTAssertEqual(statuses.map(\.description), [
            "SessionStatus(storedUnverified)",
            "SessionStatus(liveAccepted)",
            "SessionStatus(expired)",
            "SessionStatus(invalidated)",
            "SessionStatus(locked)"
        ])
        XCTAssertTrue(statuses.allSatisfy { !$0.debugDescription.contains(fixture.sessionID.rawValue.uuidString) })
        XCTAssertEqual(SessionExpiryEvidence.unknown, .unknown)
        requireSendable(SessionStatus.self)
    }

    func testTransferCandidateAndOwnerApprovedBatchBindScopeAndCompareAndSwapRevision() throws {
        let fixture = try Fixture()
        let candidate = try fixture.transferCandidate()
        XCTAssertNoThrow(try candidate.validate(at: fixture.now))

        let membership = try fixture.teamMembership(id: 70, team: 71)
        let account = try fixture.accountRecord(
            status: .unverified,
            revision: 5,
            verifiedIdentity: nil
        )
        let batch = try OwnerApprovedAccountBatch(
            id: Fixture.uuid(72),
            candidateID: candidate.id,
            candidateRevision: candidate.revision,
            operation: candidate.operation,
            scope: candidate.scope,
            account: account,
            memberships: [membership],
            expectedAccountRevision: AccountRecordRevision(rawValue: 4),
            stagedMaterial: candidate.stagedMaterial,
            deadline: candidate.deadline
        )
        XCTAssertNoThrow(try batch.validate(candidate: candidate, at: fixture.now))

        let updatedCandidate = AccountTransferCandidate(
            id: candidate.id,
            operation: candidate.operation,
            scope: candidate.scope,
            revision: TransferCandidateRevision(rawValue: 2),
            emailLocator: candidate.emailLocator,
            claimedIdentity: candidate.claimedIdentity,
            stagedMaterial: candidate.stagedMaterial,
            deadline: candidate.deadline
        )
        XCTAssertThrowsError(try batch.validate(candidate: updatedCandidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let foreign = try fixture.transferCandidate(id: 73, account: AccountID(rawValue: Fixture.uuid(74)))
        XCTAssertThrowsError(try batch.validate(candidate: foreign, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try OwnerApprovedAccountBatch(
            id: Fixture.uuid(75),
            candidateID: candidate.id,
            candidateRevision: candidate.revision,
            operation: candidate.operation,
            scope: candidate.scope,
            account: fixture.accountRecord(status: .unverified, revision: 6, verifiedIdentity: nil),
            memberships: [membership],
            expectedAccountRevision: AccountRecordRevision(rawValue: 4),
            stagedMaterial: candidate.stagedMaterial,
            deadline: candidate.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try candidate.validate(at: MonotonicInstant(uptimeNanoseconds: 200))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(batch.debugDescription.contains(candidate.emailLocator.rawValue))
    }

    func testLogoutRetentionCannotRetainAccountCredentialsAndAdvancesGenerations() throws {
        let fixture = try Fixture()
        let retention = LogoutRetention(signingIdentities: .retainWithinOwnerScope, providerState: .remove,
                                        anisetteHeaders: .retainWithinOwnerScope, sideSignHeaders: .remove)
        let input = fixture.loginInput()
        let account = AccountReference(accountID: fixture.accountID, revision: AccountRecordRevision(rawValue: 3),
                                       generation: fixture.accountGeneration)
        let context = try AccountLogoutContext(account: account, scope: fixture.teamScope(), selectionRevision: 2,
                                               operation: input.operation, deadline: input.deadline)
        let request = AccountLogoutRequest(context: context, retention: retention)
        let receipt = try LogoutReceipt(request: request, accountGeneration: fixture.accountGeneration.successor(),
                                        sessionGeneration: fixture.sessionGeneration.successor())
        XCTAssertTrue(receipt.accountCredentialsRemoved)
        XCTAssertTrue(retention.accountCredentialsAreRemoved)
        XCTAssertEqual(receipt.request, request)
        XCTAssertNotEqual(receipt.retention.anisetteHeaders, receipt.retention.sideSignHeaders)
        XCTAssertThrowsError(try LogoutReceipt(request: request, accountGeneration: fixture.accountGeneration,
                                               sessionGeneration: fixture.sessionGeneration.successor())) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExternalAccountsFakeUsesCanonicalDecisionPortAndFailsBeforeEffects() async throws {
        let fixture = try Fixture()
        let input = fixture.loginInput()
        let snapshot = try fixture.accountRecord(status: .verified).snapshot(memberships: [])
        let decisionID = DecisionID(rawValue: Fixture.uuid(80))

        let accepting = AccountsPortFake(now: fixture.now, snapshot: snapshot)
        let accepted = try await accepting.login(input, decisions: DecisionPortFake(mode: .approve))
        XCTAssertEqual(accepted, snapshot)
        let acceptedEffects = await accepting.effectCount()
        XCTAssertEqual(acceptedEffects, 1)

        let stale = AccountsPortFake(now: fixture.now, snapshot: snapshot)
        do {
            _ = try await stale.login(input, decisions: DecisionPortFake(mode: .staleGeneration))
            XCTFail("A decision from a stale account generation must fail before effects.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        let staleEffects = await stale.effectCount()
        XCTAssertEqual(staleEffects, 0)

        let duplicate = AccountsPortFake(
            now: fixture.now,
            snapshot: snapshot,
            consumedDecisionIDs: [decisionID]
        )
        do {
            _ = try await duplicate.login(input, decisions: DecisionPortFake(mode: .approve))
            XCTFail("Consumed consent must not be reused.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
        let duplicateEffects = await duplicate.effectCount()
        XCTAssertEqual(duplicateEffects, 0)

        let staleAttempt = AccountsPortFake(now: fixture.now, snapshot: snapshot)
        do {
            _ = try await staleAttempt.login(input, decisions: DecisionPortFake(mode: .staleAttempt))
            XCTFail("Consent from another attempt must fail before effects.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        let staleAttemptEffects = await staleAttempt.effectCount()
        XCTAssertEqual(staleAttemptEffects, 0)

        let expiredDecision = AccountsPortFake(
            now: fixture.now,
            snapshot: snapshot,
            decisionValidationTime: MonotonicInstant(uptimeNanoseconds: 300)
        )
        do {
            _ = try await expiredDecision.login(input, decisions: DecisionPortFake(mode: .approve))
            XCTFail("Consent at its exact deadline must fail before effects.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded)
        }
        let expiredEffects = await expiredDecision.effectCount()
        XCTAssertEqual(expiredEffects, 0)

        let headlessInput = fixture.loginInput(interactionPolicy: .backgroundReadOnly)
        let headless = AccountsPortFake(now: fixture.now, snapshot: snapshot)
        do {
            _ = try await headless.login(headlessInput, decisions: DecisionPortFake(mode: .approve))
            XCTFail("Authentication consent cannot be supplied through a headless interaction path.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .unavailable)
        }
        let headlessEffects = await headless.effectCount()
        XCTAssertEqual(headlessEffects, 0)

        let cancelled = AccountsPortFake(now: fixture.now, snapshot: snapshot)
        do {
            _ = try await cancelled.login(input, decisions: DecisionPortFake(mode: .cancel))
            XCTFail("Cancellation must propagate before an account mutation is accepted.")
        } catch is CancellationError {
            // Expected: cancellation is preserved by the port boundary.
        }
        let cancelledEffects = await cancelled.effectCount()
        XCTAssertEqual(cancelledEffects, 0)
    }
}

private struct Fixture {
    let installationID: InstallationID
    let accountID: AccountID
    let teamID: AppleTeamID
    let sessionID: SessionID
    let accountGeneration: AccountGeneration
    let sessionGeneration: SessionGeneration
    let teamGeneration: TeamGeneration
    let operation: OperationIdentity
    let now: MonotonicInstant
    let email: AccountEmailLocator
    let provider: ProviderPolicyReference
    let claim: AppleAccountIdentityClaim

    var verifiedIdentity: VerifiedAppleAccountIdentity { VerifiedAppleAccountIdentity(claim: claim) }
    var otherAttempt: OperationIdentity {
        OperationIdentity(operationID: operation.operationID, attemptID: AttemptID(rawValue: Self.uuid(6)))
    }
    init() throws {
        installationID = InstallationID(rawValue: Self.uuid(1))
        accountID = AccountID(rawValue: Self.uuid(2))
        teamID = AppleTeamID(rawValue: "TEAM-ABC")
        sessionID = SessionID(rawValue: Self.uuid(3))
        accountGeneration = AccountGeneration(rawValue: 4)
        sessionGeneration = SessionGeneration(rawValue: 6)
        teamGeneration = TeamGeneration(rawValue: 7)
        operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(4)),
            attemptID: AttemptID(rawValue: Self.uuid(5))
        )
        now = MonotonicInstant(uptimeNanoseconds: 100)
        email = try AccountEmailLocator(rawValue: "owner@example.test")
        provider = try ProviderPolicyReference(
            providerID: ProviderID(rawValue: "remote-provider"),
            revision: ProviderConfigurationRevision(rawValue: 2)
        )
        claim = try AppleAccountIdentityClaim(
            realmID: AppleRealmID(rawValue: "apple.com"),
            dsid: AppleDSID(rawValue: "1234567890")
        )
    }

    static let secretMarker = "synthetic-secret-value"

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    func accountScope() throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: accountID,
            accountGeneration: accountGeneration
        )
    }

    func teamScope() throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            teamID: teamID,
            teamGeneration: teamGeneration
        )
    }

    func accountTeamScope(account: AccountID) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: account,
            accountGeneration: accountGeneration
        )
    }

    func accountReference(
        account: AccountID? = nil,
        revision: UInt64 = 3,
        generation: AccountGeneration? = nil
    ) -> AccountReference {
        AccountReference(
            accountID: account ?? accountID,
            revision: AccountRecordRevision(rawValue: revision),
            generation: generation ?? accountGeneration
        )
    }

    func secretInput(
        purpose: ProtectedValuePurpose = .accountCredential,
        consumer: ProtectedValueOwner = .accounts,
        operation: OperationIdentity? = nil,
        scope: AccountTeamScope? = nil,
        generations: ContextGenerations? = nil,
        deadline: MonotonicDeadline? = nil
    ) -> SecretInput {
        let expectedScope = scope ?? (try! accountScope())
        return SecretInput(
            id: Self.uuid(7),
            issuer: .appPresentation,
            intendedConsumer: consumer,
            purpose: purpose,
            operation: operation ?? self.operation,
            scope: expectedScope.scope,
            generations: generations ?? expectedScope.generations,
            deadline: deadline ?? MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        )
    }

    func loginInput(
        operation: OperationIdentity? = nil,
        password: SecretInput? = nil,
        deadline: MonotonicDeadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 300)),
        interactionPolicy: InteractionPolicy = .foreground
    ) -> LoginInput {
        LoginInput(
            operation: operation ?? self.operation,
            scope: try! accountScope(),
            emailLocator: email,
            password: password ?? secretInput(),
            providerPolicy: provider,
            deadline: deadline,
            interactionPolicy: interactionPolicy
        )
    }

    func challenge(operation: OperationIdentity? = nil) -> ChallengeID {
        try! ChallengeID(
            rawValue: Self.uuid(8),
            operation: operation ?? self.operation,
            scope: try! accountScope(),
            kind: .twoFactor,
            permittedMethods: [.sms, .trustedDevice],
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        )
    }

    func accountCredentialReference(
        account: AccountID? = nil,
        scope: AccountTeamScope? = nil,
        generations: ContextGenerations? = nil
    ) -> SecretRef {
        let expectedScope = scope ?? (try! accountScope())
        return SecretRef(
            id: Self.uuid(9),
            owner: .accounts,
            purpose: .accountCredential,
            scope: account == nil ? expectedScope.scope : (try! Scope(installationID: installationID, accountID: account!)),
            generations: generations ?? expectedScope.generations,
            protectionClass: .accountCredential
        )
    }

    func sessionCredentialReference(account: AccountID? = nil) -> SecretRef {
        let scope = account ?? accountID
        return SecretRef(
            id: Self.uuid(10),
            owner: .accounts,
            purpose: .accountCredential,
            scope: try! Scope(installationID: installationID, accountID: scope),
            generations: ContextGenerations(account: accountGeneration, session: sessionGeneration),
            protectionClass: .accountCredential
        )
    }

    func sessionReference(account: AccountID? = nil) -> SessionReference {
        SessionReference(
            sessionID: sessionID,
            accountID: account ?? accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            providerPolicy: provider
        )
    }

    func sessionLease() throws -> SessionLease {
        try SessionLease(
            leaseID: Self.uuid(11),
            reference: sessionReference(),
            scope: try teamScope(),
            purpose: .portalRead,
            credentialReference: sessionCredentialReference(),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200)),
            issuedAt: now
        )
    }

    func teamMembership(
        id: UInt8,
        team: UInt8,
        account: AccountID? = nil,
        revision: UInt64 = 2
    ) throws -> TeamMembershipSnapshot {
        let key = AccountTeamKey(
            accountID: account ?? accountID,
            appleTeamID: AppleTeamID(rawValue: "TEAM-\(team)")
        )
        let reference = TeamMembershipReference(
            membershipID: TeamMembershipID(rawValue: Self.uuid(id)),
            accountTeam: key,
            revision: TeamMembershipRevision(rawValue: revision)
        )
        return try TeamMembershipSnapshot(
            reference: reference,
            displayName: "Synthetic Team \(team)",
            kind: .organization,
            program: .paid,
            permissionEvidence: [
                TeamPermissionEvidence(
                    code: TeamPermissionCode(rawValue: "app.create"),
                    granted: true,
                    evidenceLevel: .serviceAcknowledged,
                    observedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ],
            quotaEvidence: [
                TeamQuotaEvidence(
                    code: TeamQuotaCode(rawValue: "device.limit"),
                    observedValue: 1,
                    limit: 3,
                    evidenceLevel: .claim,
                    observedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            ],
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    func accountRecord(
        account: AccountID? = nil,
        status: AccountLifecycleStatus,
        revision: UInt64 = 3,
        verifiedIdentity: VerifiedAppleAccountIdentity? = nil,
        credentialReference: SecretRef? = nil
    ) throws -> AccountRecord {
        try AccountRecord(
            reference: accountReference(account: account, revision: revision),
            installationID: installationID,
            emailLocator: email,
            displayName: "Synthetic account",
            verifiedIdentity: verifiedIdentity ?? (status == .verified ? self.verifiedIdentity : nil),
            status: status,
            selectedMembership: nil,
            credentialReference: credentialReference
        )
    }

    func transferCandidate(
        id: UInt8 = 69,
        account: AccountID? = nil
    ) throws -> AccountTransferCandidate {
        let candidateAccount = account ?? accountID
        let candidateScope = try accountTeamScope(account: candidateAccount)
        let staged = SecretRef(
            id: Self.uuid(id),
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: candidateScope.scope,
            generations: candidateScope.generations,
            protectionClass: .transferMaterial
        )
        return AccountTransferCandidate(
            id: AccountTransferCandidateID(rawValue: Self.uuid(id)),
            operation: operation,
            scope: candidateScope,
            revision: TransferCandidateRevision(rawValue: 1),
            emailLocator: email,
            claimedIdentity: claim,
            stagedMaterial: staged,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        )
    }
}

private enum DecisionPortMode: Sendable {
    case approve
    case staleGeneration
    case staleAttempt
    case cancel
}

private struct DecisionPortFake: DecisionPort {
    let mode: DecisionPortMode

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        guard interaction == .foreground else {
            throw Failure(
                classification: FailureClassification(
                    domain: .userInteraction,
                    code: .unavailable,
                    phase: .awaitingDecision,
                    retry: .userAction,
                    effectCertainty: .unavailable,
                    recoveryAction: .none
                ),
                operationID: request.operationID,
                attemptID: request.attemptID
            )
        }
        if mode == .cancel { throw CancellationError() }
        let generations: ContextGenerations
        switch mode {
        case .approve, .cancel:
            generations = request.generations
        case .staleGeneration:
            generations = ContextGenerations(
                account: AccountGeneration(rawValue: (request.generations.account?.rawValue ?? 0) + 1),
                session: request.generations.session,
                team: request.generations.team,
                device: request.generations.device,
                pairing: request.generations.pairing
            )
        case .staleAttempt:
            generations = request.generations
        }
        return DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: mode == .staleAttempt ? AttemptID(rawValue: Fixture.uuid(90)) : request.attemptID,
            generations: generations,
            choice: .approve
        )
    }
}

private actor AccountsPortFake: AccountsPort {
    private let now: MonotonicInstant
    private let decisionValidationTime: MonotonicInstant?
    private let snapshot: AccountSnapshot
    private let consumedDecisionIDs: Set<DecisionID>
    private var effects = 0

    init(
        now: MonotonicInstant,
        snapshot: AccountSnapshot,
        consumedDecisionIDs: Set<DecisionID> = [],
        decisionValidationTime: MonotonicInstant? = nil
    ) {
        self.now = now
        self.decisionValidationTime = decisionValidationTime
        self.snapshot = snapshot
        self.consumedDecisionIDs = consumedDecisionIDs
    }

    func login(_ input: LoginInput, decisions: DecisionPort) async throws -> AccountSnapshot {
        try input.validate(at: now)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(80)),
            operationID: input.operation.operationID,
            attemptID: input.operation.attemptID,
            generations: input.scope.generations,
            deadline: input.deadline,
            choices: [.approve, .reject]
        )
        let answer = try await decisions.request(request, interaction: input.interactionPolicy)
        let context = DecisionValidationContext(
            operationID: input.operation.operationID,
            attemptID: input.operation.attemptID,
            generations: input.scope.generations,
            consumedRequestIDs: consumedDecisionIDs
        )
        let choice: DecisionChoice
        do {
            choice = try request.validate(answer, in: context, at: decisionValidationTime ?? now)
        } catch let error as DecisionValidationError {
            let code: FailureCode
            switch error {
            case .generationMismatch, .operationMismatch, .attemptMismatch:
                code = .staleGeneration
            case .expired:
                code = .deadlineExceeded
            case .alreadyConsumed, .requestMismatch, .choiceNotOffered:
                code = .invalidInput
            }
            throw Failure(
                classification: FailureClassification(
                    domain: .authentication,
                    code: code,
                    phase: .awaitingDecision,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .startNewAttempt
                ),
                operationID: input.operation.operationID,
                attemptID: input.operation.attemptID,
                scope: input.scope.scope
            )
        }
        guard choice == .approve else {
            throw Failure(
                classification: FailureClassification(
                    domain: .userInteraction,
                    code: .userRejected,
                    phase: .awaitingDecision,
                    retry: .userAction,
                    effectCertainty: .cancelled,
                    recoveryAction: .none
                ),
                operationID: input.operation.operationID,
                attemptID: input.operation.attemptID,
                scope: input.scope.scope
            )
        }
        effects += 1
        return snapshot
    }

    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress {
        try challenge.validate(answer: answer, at: now)
        return try AccountChallengeProgress(
            operation: challenge.operation,
            scope: challenge.scope,
            revision: 1,
            progress: .waiting(challenge)
        )
    }

    func restore(_ account: AccountID) async throws -> SessionStatus {
        .invalidated(SessionReference(
            sessionID: SessionID(rawValue: Fixture.uuid(91)),
            accountID: account,
            accountGeneration: AccountGeneration(rawValue: 0),
            sessionGeneration: SessionGeneration(rawValue: 0),
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "test"),
                revision: ProviderConfigurationRevision(rawValue: 0)
            )
        ))
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        throw unavailableFailure(scope: scope.scope)
    }

    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws {}
    func invalidate(_ account: AccountID, reason: SessionInvalidation) async {}
    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws {}

    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch {
        throw unavailableFailure(scope: candidate.scope.scope)
    }

    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt {
        throw unavailableFailure()
    }

    func effectCount() -> Int { effects }

    private func unavailableFailure(scope: Scope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authentication,
                code: .unavailable,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            scope: scope
        )
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}
