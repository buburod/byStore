import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTIDN0017Tests: XCTestCase {
    func testPublicValuesAreSendableImmutableAndExternalFakeConforms() throws {
        let fixture = try Fixture()
        let fake: any IdentitiesPort = IdentityPortFake(fixture: fixture, lastGood: try fixture.report())

        XCTAssertNotNil(fake)
        requireSendable(IdentityAcquisition.self)
        requireSendable(IdentitySelection.self)
        requireSendable(SigningLease.self)
        requireSendable(IdentityReport.self)
        requireSendable(IdentityInventoryRequest.self)
        requireSendable(IdentityInventoryCursor.self)
        requireSendable(IdentityInventoryPage.self)
        requireSendable(IdentityInventoryAttestation.self)
        requireSendable(IdentityReference.self)
        requireSendable(IdentityProtectedTransferPurpose.self)
        requireSendable(IdentityProtectedDestinationRequest.self)
        requireSendable(IdentityProtectedDestinationAdmission.self)
        requireSendable(IdentityProtectedTransferApproval.self)
        requireSendable(IdentityProtectedTransferRequest.self)
        requireSendable(IdentityProtectedHandoffReceipt.self)
        requireSendable(IdentityReceipt.self)
        requireSendable(ProtectedIdentityInput.self)
        requireSendable(IdentityCandidate.self)
        requireSendable(ImportAuthorization.self)
        requireSendable(IdentityImportRiskPrompt.self)
        requireSendable(OwnerApprovedIdentityBatch.self)
        requireSendable(IdentitiesPort.self)
    }

    func testProtectedTransferBindingSeparatesExportFromKeyCopyWithoutExposingDestinationSafety() throws {
        let fixture = try Fixture()

        for purpose in IdentityProtectedTransferPurpose.allCases {
            let destination = try fixture.destinationRequest(purpose: purpose)
            let admission = IdentityProtectedDestinationAdmission(id: Fixture.uuid(91), request: destination)
            let approval = try fixture.approval(for: admission)
            let request = try IdentityProtectedTransferRequest(
                approval: approval,
                protection: fixture.exportProtection(destination: destination.destination, recipient: destination.recipientID,
                    purpose: purpose.protectionPurpose)
            )

            try request.validate(at: fixture.now)
            XCTAssertEqual(request.identity, destination.identity)
            XCTAssertEqual(request.operation, fixture.operation)
            XCTAssertEqual(request.purpose, purpose)
            XCTAssertEqual(request.destinationAdmission, admission)
            XCTAssertFalse(request.description.contains(destination.identity.identityID.rawValue.uuidString))
            XCTAssertFalse(request.debugDescription.contains(destination.recipientID.uuidString))
        }

        let keyCopy = try fixture.destinationRequest(purpose: .protectedKeyCopy)
        let export = try fixture.destinationRequest(purpose: .portableExport)
        XCTAssertNotEqual(keyCopy.purpose, export.purpose)
        XCTAssertEqual(keyCopy.format, .pkcs12Identity)
        XCTAssertEqual(export.format, .pkcs12Identity)
        XCTAssertFalse(isCodable(IdentityProtectedDestinationAdmission.self))
        XCTAssertFalse(isCodable(IdentityProtectedTransferApproval.self))
        XCTAssertFalse(isCodable(IdentityProtectedTransferRequest.self))
        XCTAssertFalse(isCodable(IdentityProtectedHandoffReceipt.self))
    }

    func testProtectedTransferRejectsWrongIdentityAttemptGenerationDestinationAndConsent() throws {
        let fixture = try Fixture()
        let destination = try fixture.destinationRequest(purpose: .protectedKeyCopy)
        let admission = IdentityProtectedDestinationAdmission(id: Fixture.uuid(92), request: destination)
        let validDecision = try fixture.decisionRequest(for: admission)
        let validAnswer = fixture.decisionAnswer(for: validDecision)

        let wrongAttempt = try DecisionRequest(
            id: validDecision.id,
            operationID: validDecision.operationID,
            attemptID: AttemptID(rawValue: Fixture.uuid(93)),
            generations: validDecision.generations,
            deadline: validDecision.deadline,
            choices: [.approve, .reject]
        )
        XCTAssertThrowsError(try IdentityProtectedTransferApproval(
            admission: admission, decisionRequest: wrongAttempt, answer: validAnswer
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let wrongGeneration = try DecisionRequest(
            id: validDecision.id,
            operationID: validDecision.operationID,
            attemptID: validDecision.attemptID,
            generations: fixture.otherKeyGenerations,
            deadline: validDecision.deadline,
            choices: [.approve, .reject]
        )
        XCTAssertThrowsError(try IdentityProtectedTransferApproval(
            admission: admission, decisionRequest: wrongGeneration, answer: validAnswer
        )) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }

        let noApprovalChoice = try DecisionRequest(
            id: validDecision.id,
            operationID: validDecision.operationID,
            attemptID: validDecision.attemptID,
            generations: validDecision.generations,
            deadline: validDecision.deadline,
            choices: [.reject]
        )
        XCTAssertThrowsError(try IdentityProtectedTransferApproval(
            admission: admission,
            decisionRequest: noApprovalChoice,
            answer: fixture.decisionAnswer(for: noApprovalChoice, choice: .reject)
        )) { XCTAssertEqual(($0 as? Failure)?.code, .userRejected) }

        let approval = try fixture.approval(for: admission)
        XCTAssertThrowsError(try IdentityProtectedTransferRequest(
            approval: approval,
            protection: fixture.exportProtection(destination: destination.destination, recipient: Fixture.uuid(94))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        XCTAssertThrowsError(try IdentityProtectedTransferRequest(
            approval: approval,
            protection: fixture.exportProtection(destination: .shareBridge, recipient: destination.recipientID)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let plaintextProtection = ExportProtection(
            owner: .identities,
            purpose: .identityKeyCopy,
            recipientID: destination.recipientID,
            destination: destination.destination,
            format: .pkcs12Identity,
            mode: .sanitized,
            explicitConsent: true,
            requiresPassphrase: false,
            passphrase: nil
        )
        XCTAssertThrowsError(try IdentityProtectedTransferRequest(approval: approval, protection: plaintextProtection)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let missingConsent = ExportProtection(
            owner: .identities,
            purpose: .identityKeyCopy,
            recipientID: destination.recipientID,
            destination: destination.destination,
            format: .pkcs12Identity,
            mode: .encrypted,
            explicitConsent: false,
            requiresPassphrase: false,
            passphrase: nil
        )
        XCTAssertThrowsError(try IdentityProtectedTransferRequest(approval: approval, protection: missingConsent)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let backupOnlyDestination = ExportProtection(
            owner: .identities,
            purpose: .identityKeyCopy,
            recipientID: destination.recipientID,
            destination: .helperTransfer,
            format: .pkcs12Identity,
            mode: .encrypted,
            explicitConsent: true,
            requiresPassphrase: false,
            passphrase: nil
        )
        XCTAssertThrowsError(try IdentityProtectedTransferRequest(
            approval: approval,
            protection: backupOnlyDestination
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testProtectedTransferExpiresAndUnimplementedOwnerAdmissionFailsClosed() async throws {
        let fixture = try Fixture()
        let destination = try fixture.destinationRequest(purpose: .portableExport)
        let admission = IdentityProtectedDestinationAdmission(id: Fixture.uuid(95), request: destination)
        let request = try IdentityProtectedTransferRequest(
            approval: fixture.approval(for: admission),
            protection: fixture.exportProtection(destination: destination.destination, recipient: destination.recipientID)
        )

        XCTAssertThrowsError(try request.validate(at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let port = IdentityPortFake(fixture: fixture, lastGood: try fixture.report())
        do {
            _ = try await port.admitProtectedDestination(destination)
            XCTFail("A legacy M06 conformer must not silently admit a destination")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        do {
            _ = try await port.transferProtectedIdentity(request)
            XCTFail("A legacy M06 conformer must not silently perform a protected transfer")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
    }

    func testIdentityInventoryPagesBindExactScopeGenerationRevisionAndOrdering() throws {
        let fixture = try Fixture()
        let report = try fixture.report(revision: 4)
        let inventoryRevision = try IdentityInventoryRevision(rawValue: 9)
        let first = try IdentityReference(
            identityID: fixture.identityID,
            scope: report.scope,
            generations: report.generations,
            inventoryRevision: inventoryRevision,
            identityRevision: report.revision
        )
        let second = try IdentityReference(
            identityID: IdentityID(rawValue: Fixture.uuid(90)),
            scope: report.scope,
            generations: report.generations,
            inventoryRevision: inventoryRevision,
            identityRevision: try IdentityRevision(rawValue: 5)
        )
        let sorted = [first, second].sorted { $0.identityID.rawValue.uuidString < $1.identityID.rawValue.uuidString }
        let cursor = try IdentityInventoryCursor(
            id: Fixture.uuid(91),
            scope: report.scope,
            generations: report.generations,
            inventoryRevision: inventoryRevision,
            scannedCount: 1,
            lastIdentityID: sorted[0].identityID
        )
        let firstRequest = try IdentityInventoryRequest(scope: report.scope, generations: report.generations)
        let firstPage = try IdentityInventoryPage(
            request: firstRequest,
            inventoryRevision: inventoryRevision,
            entries: [sorted[0]],
            end: .next(cursor)
        )
        XCTAssertEqual(firstPage.entries, [sorted[0]])

        let secondRequest = try IdentityInventoryRequest(scope: report.scope, generations: report.generations, after: cursor)
        let attestation = IdentityInventoryAttestation(
            id: Fixture.uuid(92),
            scope: report.scope,
            generations: report.generations,
            inventoryRevision: inventoryRevision,
            scannedCount: 2
        )
        let secondPage = try IdentityInventoryPage(
            request: secondRequest,
            inventoryRevision: inventoryRevision,
            entries: [sorted[1]],
            end: .complete(attestation)
        )
        XCTAssertEqual(secondPage.entries, [sorted[1]])
        XCTAssertEqual(IdentityInventoryPage.capacity, 128)

        XCTAssertThrowsError(try IdentityInventoryPage(
            request: firstRequest,
            inventoryRevision: inventoryRevision,
            entries: Array(sorted.reversed()),
            end: .incomplete(.partial)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityInventoryPage(
            request: firstRequest,
            inventoryRevision: inventoryRevision,
            entries: Array(repeating: first, count: IdentityInventoryPage.capacity + 1),
            end: .incomplete(.partial)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityInventoryRequest(
            scope: report.scope,
            generations: ContextGenerations(
                account: fixture.accountGeneration,
                team: TeamGeneration(rawValue: 99)
            ),
            after: cursor
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try IdentityInventoryPage(
            request: secondRequest,
            inventoryRevision: try IdentityInventoryRevision(rawValue: 10),
            entries: [sorted[1]],
            end: .incomplete(.stale)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertFalse(first.description.contains(fixture.identityID.rawValue.uuidString))
        XCTAssertFalse(cursor.debugDescription.contains(report.scope.accountID!.rawValue.uuidString))
        XCTAssertFalse(attestation.description.contains(report.scope.teamID!.rawValue))
    }

    func testIdentityReferenceRejectsUnsupportedScopesAndGenerationShapes() throws {
        let fixture = try Fixture()
        let report = try fixture.report()
        let revision = try IdentityInventoryRevision(rawValue: 1)

        XCTAssertThrowsError(try IdentityInventoryRequest(
            scope: Scope(installationID: fixture.installationID, sourceID: SourceID(rawValue: Fixture.uuid(93))),
            generations: ContextGenerations()
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityInventoryRequest(
            scope: report.scope,
            generations: ContextGenerations(account: fixture.accountGeneration, session: SessionGeneration(rawValue: 2), team: fixture.teamGeneration)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let staleReference = try IdentityReference(
            identityID: fixture.identityID,
            scope: report.scope,
            generations: ContextGenerations(account: fixture.accountGeneration, team: TeamGeneration(rawValue: 99)),
            inventoryRevision: revision,
            identityRevision: report.revision
        )
        XCTAssertThrowsError(try IdentityInventoryPage(
            request: try IdentityInventoryRequest(scope: report.scope, generations: report.generations),
            inventoryRevision: revision,
            entries: [staleReference],
            end: .incomplete(.stale)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try IdentityReference(
            identityID: fixture.identityID,
            scope: report.scope,
            generations: ContextGenerations(
                account: fixture.accountGeneration,
                session: SessionGeneration(rawValue: 2),
                team: fixture.teamGeneration
            ),
            inventoryRevision: revision,
            identityRevision: report.revision
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testAcquisitionBindsAccountTeamSessionPurposeAndInclusiveDeadline() throws {
        let fixture = try Fixture()
        let request = try fixture.acquisition()
        let correctSession = try fixture.session(purpose: .signingIdentity)
        XCTAssertNoThrow(try request.validate(session: correctSession, at: fixture.now))

        let wrongPurpose = try fixture.session(purpose: .portalMutation)
        XCTAssertThrowsError(try request.validate(session: wrongPurpose, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let otherAccount = try fixture.teamScope(account: Fixture.accountID(70))
        let foreignSession = try fixture.session(scope: otherAccount, purpose: .signingIdentity)
        XCTAssertThrowsError(try request.validate(session: foreignSession, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let shortSession = try fixture.session(
            purpose: .signingIdentity,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 899))
        )
        XCTAssertThrowsError(try request.validate(session: shortSession, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try request.validate(
            session: correctSession,
            at: MonotonicInstant(uptimeNanoseconds: 900)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.acquisition(keyOwner: .team(AccountTeamKey(
            accountID: fixture.accountID,
            appleTeamID: AppleTeamID(rawValue: "TEAM-OTHER")
        )))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testSelectionRejectsWrongCertificateKeyOwnerTeamAndStaleContext() throws {
        let fixture = try Fixture()
        let selection = try fixture.selection()
        XCTAssertNoThrow(try selection.validate(context: fixture.context()))

        XCTAssertThrowsError(try IdentitySelection(
            identityID: fixture.identityID,
            signingKey: fixture.signingKey(certificate: "c"),
            keyOwner: .team(AccountTeamKey(
                accountID: fixture.accountID,
                appleTeamID: AppleTeamID(rawValue: "TEAM-OTHER")
            )),
            keyGenerations: fixture.keyGenerations,
            policy: fixture.policy
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let otherContext = try fixture.context(account: Fixture.accountID(71))
        XCTAssertThrowsError(try selection.validate(context: otherContext)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let staleContext = try fixture.context(teamGeneration: 99)
        XCTAssertThrowsError(try selection.validate(context: staleContext)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let loggedOutContext = try fixture.context(includeSessionGeneration: false)
        XCTAssertThrowsError(try selection.validate(context: loggedOutContext)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let localPolicy = try IdentityPolicy(
            use: .localSigning,
            requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false,
            maximumRevocationEvidenceAgeSeconds: nil
        )
        let localSelection = try fixture.selection(policy: localPolicy)
        XCTAssertNoThrow(try localSelection.validate(context: loggedOutContext))
    }

    func testSigningLeaseUsesOnlyProtectedReferencesAndRejectsOwnerScopeGenerationExpiryAndCancellation() async throws {
        let fixture = try Fixture()
        let selection = try fixture.selection()
        let context = try fixture.context()
        let lease = try fixture.signingLease(selection: selection, context: context)
        XCTAssertNoThrow(try lease.validate(
            selection: selection,
            operation: fixture.operation,
            context: context,
            at: fixture.now
        ))

        XCTAssertThrowsError(try fixture.signingLease(
            selection: selection,
            context: context,
            keyReference: fixture.keyReference(owner: .pairing, purpose: .pairingCredential)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.signingLease(
            selection: selection,
            context: context,
            keyReference: fixture.keyReference(scope: fixture.otherScope.scope)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.signingLease(
            selection: selection,
            context: context,
            keyReference: fixture.keyReference(generations: fixture.otherKeyGenerations)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try lease.validate(
            selection: selection,
            operation: fixture.otherOperation,
            context: context,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try lease.validate(
            selection: selection,
            operation: fixture.operation,
            context: context,
            at: MonotonicInstant(uptimeNanoseconds: 900)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let cancellation = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try lease.validate(
                    selection: selection,
                    operation: fixture.operation,
                    context: context,
                    at: fixture.now
                )
                return nil as Failure?
            } catch let failure as Failure {
                return failure
            } catch {
                return nil as Failure?
            }
        }.value
        XCTAssertEqual(cancellation?.code, .cancelled)

        XCTAssertFalse(lease.description.contains(fixture.keyReference().id.uuidString))
        XCTAssertFalse(lease.debugDescription.contains(fixture.identityID.rawValue.uuidString))
        XCTAssertFalse(Mirror(reflecting: lease).children.contains { $0.label == "keyBytes" })
        XCTAssertFalse(isCodable(SigningLease.self))
        XCTAssertFalse(isCodable(ProtectedIdentityInput.self))
    }

    func testCurrentStatusIsBoundToTheExactIdentityAndItsFreshness() throws {
        let fixture = try Fixture()
        let report = try fixture.report(revocationStatus: .unknown, revision: 3)
        let reference = try fixture.identityReference()
        let policy = try fixture.policy
        let now = fixture.wallNow
        func good(_ identity: IdentityReference, certificate: CertificateID,
                  observedAt: Date, validUntil: Date) throws -> CertificateStatusEvidence {
            try CertificateStatusEvidence(identity: identity, certificateID: certificate,
                status: .good, evidenceLevel: .cryptographicallyVerified, observedAt: observedAt,
                platformValidUntil: validUntil, nextAction: nil)
        }
        let current = try good(reference, certificate: report.certificate.certificateID,
                               observedAt: now, validUntil: now.addingTimeInterval(60))
        XCTAssertNoThrow(try policy.validate(report, at: now, statusEvidence: current))
        let old = try good(reference, certificate: report.certificate.certificateID,
                           observedAt: now.addingTimeInterval(-86_401), validUntil: now.addingTimeInterval(3600))
        let otherLeaf = try good(reference, certificate: CertificateID(digest: fixture.priorDigest),
                                 observedAt: now, validUntil: now.addingTimeInterval(60))
        let revoked = try CertificateStatusEvidence(identity: reference, certificateID: report.certificate.certificateID,
            status: .revoked, evidenceLevel: .cryptographicallyVerified, observedAt: now,
            platformValidUntil: now.addingTimeInterval(60), nextAction: .replaceCertificate)
        let otherIdentity = try report.revised(to: IdentityRevision(rawValue: 4))
        for (sample, when, status) in [
            (report, now.addingTimeInterval(60), current),
            (report, now, old), (report, now, otherLeaf), (report, now, revoked), (otherIdentity, now, current)
        ] {
            XCTAssertThrowsError(try policy.validate(sample, at: when, statusEvidence: status)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }
        let local = try IdentityPolicy(use: .localSigning, requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil)
        XCTAssertNoThrow(try local.validate(report, at: now))
        XCTAssertThrowsError(try local.validate(report, at: now, statusEvidence: revoked)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testIdentityReportSeparatesTrustCorrespondenceRevocationFreshnessAndProfiles() throws {
        let fixture = try Fixture()
        let report = try fixture.report()
        XCTAssertNoThrow(try report.validate(
            selection: fixture.selection(),
            policy: fixture.policy,
            at: fixture.wallNow
        ))
        XCTAssertEqual(report.profileMembership.status, .present)
        XCTAssertEqual(report.profileMembership.profileIDs.count, 1)

        let staleEvidence = try fixture.report(revocationObservedAt: fixture.wallNow.addingTimeInterval(-90_000))
        XCTAssertThrowsError(try staleEvidence.validate(
            selection: fixture.selection(),
            policy: fixture.policy,
            at: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let mismatchedKey = try fixture.report(correspondence: .mismatch)
        XCTAssertThrowsError(try mismatchedKey.validate(
            selection: fixture.selection(),
            policy: fixture.policy,
            at: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let untrusted = try fixture.report(issuerTrust: .untrusted)
        XCTAssertThrowsError(try untrusted.validate(
            selection: fixture.selection(),
            policy: fixture.policy,
            at: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let revoked = try fixture.report(revocationStatus: .revoked)
        XCTAssertThrowsError(try revoked.validate(
            selection: fixture.selection(),
            policy: fixture.policy,
            at: fixture.wallNow
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let retained = try fixture.report(lifecycleStatus: .retainedLocalOnly)
        let localPolicy = try IdentityPolicy(
            use: .localSigning,
            requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false,
            maximumRevocationEvidenceAgeSeconds: nil
        )
        XCTAssertNoThrow(try localPolicy.validate(retained, at: fixture.wallNow))
        XCTAssertThrowsError(try fixture.policy.validate(retained, at: fixture.wallNow)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try CertificateDistinguishedName(rawValue: "CN=bad\nforged")) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityPolicy(
            use: .appleService,
            requiresTrustedIssuer: true,
            requiresPositiveRevocationEvidence: true,
            maximumRevocationEvidenceAgeSeconds: 0
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        XCTAssertThrowsError(try CertificateValidity(notBefore: fixture.wallNow, notAfter: fixture.wallNow)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityProfileMembership(status: .present, profileIDs: [])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try CertificateRevocationEvidence(
            status: .unknown,
            evidenceLevel: .claim,
            observedAt: nil
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try IdentityRevision(rawValue: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertFalse(report.description.contains(fixture.identityID.rawValue.uuidString))
        XCTAssertFalse(report.debugDescription.contains(fixture.certificateID.digest.hex))
    }

    func testRevocationPreconditionBindsExactSharedEffectAndReceiptCertainty() throws {
        let fixture = try Fixture()
        let precondition = try fixture.effectPrecondition()
        let session = try fixture.session(purpose: .signingIdentity)
        let effect = fixture.effect()
        XCTAssertNoThrow(try precondition.validate(session: session, effect: effect, at: fixture.now))

        let mismatches = [
            fixture.effect(attempt: AttemptID(rawValue: Fixture.uuid(71))),
            fixture.effect(subjects: [.team(fixture.accountTeam)]),
            fixture.effect(priorDigest: fixture.digest("c")),
            fixture.effect(scope: try fixture.otherScope.scope),
            fixture.effect(kind: .artifactWrite),
            fixture.effect(requiresObservation: false)
        ]
        for mismatch in mismatches {
            XCTAssertThrowsError(try precondition.validate(session: session, effect: mismatch, at: fixture.now)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }
        let wrongPurpose = try fixture.session(purpose: .portalRead)
        XCTAssertThrowsError(try precondition.validate(session: wrongPurpose, effect: effect, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let confirmed = try fixture.identityReceipt(effect: effect, certainty: .confirmed, outcome: .revoked)
        XCTAssertFalse(confirmed.requiresReconciliation)
        let unknown = try fixture.identityReceipt(effect: effect, certainty: .unknown, outcome: .unknown)
        XCTAssertTrue(unknown.requiresReconciliation)
        XCTAssertEqual(unknown.certainty, .unknown)
        XCTAssertThrowsError(try fixture.identityReceipt(effect: effect, certainty: .confirmed, outcome: .unknown)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testProtectedImportInputRejectsWrongOwnerAttemptScopeGenerationExpiryAndBounds() throws {
        let fixture = try Fixture()
        let input = try fixture.protectedInput()
        XCTAssertNoThrow(try input.validate(at: fixture.now))

        let validPassword = try fixture.protectedInput(password: fixture.secretInput(purpose: .identityImportPassword))
        XCTAssertNoThrow(try validPassword.validate(at: fixture.now))
        let wrongPasswordPurpose = try fixture.protectedInput(password: fixture.secretInput(purpose: .signingKey))
        XCTAssertThrowsError(try wrongPasswordPurpose.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongPasswordOperation = try fixture.protectedInput(password: fixture.secretInput(
            purpose: .identityImportPassword,
            operation: fixture.otherOperation
        ))
        XCTAssertThrowsError(try wrongPasswordOperation.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongPasswordScope = try fixture.protectedInput(password: fixture.secretInput(
            purpose: .identityImportPassword,
            scope: fixture.otherScope.scope
        ))
        XCTAssertThrowsError(try wrongPasswordScope.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongPasswordGeneration = try fixture.protectedInput(password: fixture.secretInput(
            purpose: .identityImportPassword,
            generations: fixture.otherGenerations
        ))
        XCTAssertThrowsError(try wrongPasswordGeneration.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongOwner = try fixture.protectedInput(material: fixture.secretInput(
            issuer: .accounts,
            consumer: .identities
        ))
        XCTAssertThrowsError(try wrongOwner.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongPurpose = try fixture.protectedInput(material: fixture.secretInput(purpose: .identityExport))
        XCTAssertThrowsError(try wrongPurpose.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongAttempt = try fixture.protectedInput(material: fixture.secretInput(operation: fixture.otherOperation))
        XCTAssertThrowsError(try wrongAttempt.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongScope = try fixture.protectedInput(material: fixture.secretInput(scope: fixture.otherScope.scope))
        XCTAssertThrowsError(try wrongScope.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongGeneration = try fixture.protectedInput(material: fixture.secretInput(generations: fixture.otherGenerations))
        XCTAssertThrowsError(try wrongGeneration.validate(at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try input.validate(at: MonotonicInstant(uptimeNanoseconds: 900))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.protectedInput(maximumByteCount: 0)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.protectedInput(maximumByteCount: ProtectedIdentityInput.maximumInputBytes + 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        XCTAssertFalse(input.description.contains(input.material.id.uuidString))
        XCTAssertFalse(input.debugDescription.contains(fixture.identityID.rawValue.uuidString))
        XCTAssertFalse(isCodable(ProtectedIdentityInput.self))
    }

    func testImportRiskAcknowledgementBindsDigestRiskSetDecisionAndExactCandidate() throws {
        let fixture = try Fixture()
        let candidate = try fixture.candidate()
        let authorization = fixture.authorization(candidate: candidate)
        XCTAssertNoThrow(try authorization.validate(candidate: candidate, at: fixture.now))
        XCTAssertEqual(authorization.riskAcknowledgement?.risks, candidate.importEvidence?.risks)
        XCTAssertEqual(authorization.riskAcknowledgement?.inputDigest, candidate.importEvidence?.inputDigest)

        let missingAcknowledgement = ImportAuthorization(
            authorizationID: Fixture.uuid(201),
            decisionID: DecisionID(rawValue: Fixture.uuid(202)),
            operation: candidate.operation,
            candidateID: candidate.id,
            candidateRevision: candidate.revision,
            scope: candidate.scope,
            generations: candidate.generations,
            keyOwner: .team(fixture.accountTeam),
            explicitApproval: true,
            expectedIdentityRevision: try IdentityRevision(rawValue: 3),
            deadline: fixture.deadline
        )
        XCTAssertThrowsError(try missingAcknowledgement.validate(candidate: candidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let wrongDigest = fixture.authorization(candidate: candidate, inputDigest: fixture.digest("d"))
        XCTAssertThrowsError(try wrongDigest.validate(candidate: candidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongDecision = fixture.authorization(
            candidate: candidate,
            acknowledgementDecisionID: DecisionID(rawValue: Fixture.uuid(203))
        )
        XCTAssertThrowsError(try wrongDecision.validate(candidate: candidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let incompleteRiskSet = fixture.authorization(candidate: candidate, risks: [.missingMacData])
        XCTAssertThrowsError(try incompleteRiskSet.validate(candidate: candidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertFalse(candidate.description.contains(candidate.importEvidence?.inputDigest.hex ?? ""))
        XCTAssertFalse(authorization.debugDescription.contains(candidate.operation.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: authorization).contains(candidate.importEvidence?.inputDigest.hex ?? ""))
        XCTAssertFalse(isCodable(IdentityImportEvidence.self))
        XCTAssertFalse(isCodable(IdentityImportRiskAcknowledgement.self))
    }

    func testImportRiskPromptDisclosesExactRisksAndFailsClosedOnMismatchedBinding() throws {
        let fixture = try Fixture()
        let candidate = try fixture.candidate()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(205)),
            operationID: candidate.operation.operationID,
            attemptID: candidate.operation.attemptID,
            generations: candidate.generations,
            deadline: MonotonicDeadline(instant: candidate.deadline.instant),
            choices: [.approve, .reject]
        )
        let prompt = try IdentityImportRiskPrompt(request: request, candidate: candidate)
        XCTAssertEqual(prompt.request, request)
        XCTAssertEqual(prompt.inputDigest, candidate.importEvidence?.inputDigest)
        XCTAssertEqual(prompt.risks, candidate.importEvidence?.risks)
        XCTAssertEqual(prompt.candidateID, candidate.id)
        XCTAssertEqual(prompt.candidateRevision, candidate.revision)
        XCTAssertEqual(prompt.scope, candidate.scope)
        XCTAssertEqual(prompt.generations, candidate.generations)
        XCTAssertFalse(prompt.description.contains(candidate.importEvidence?.inputDigest.hex ?? ""))
        XCTAssertFalse(prompt.debugDescription.contains(candidate.operation.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: prompt).contains(candidate.scope.accountID?.rawValue.uuidString ?? ""))
        XCTAssertFalse(isCodable(IdentityImportRiskPrompt.self))

        let wrongAttempt = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(206)),
            operationID: candidate.operation.operationID,
            attemptID: fixture.otherOperation.attemptID,
            generations: candidate.generations,
            deadline: request.deadline,
            choices: [.approve, .reject]
        )
        XCTAssertThrowsError(try IdentityImportRiskPrompt(request: wrongAttempt, candidate: candidate)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongChoices = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(207)),
            operationID: candidate.operation.operationID,
            attemptID: candidate.operation.attemptID,
            generations: candidate.generations,
            deadline: request.deadline,
            choices: [.approve]
        )
        XCTAssertThrowsError(try IdentityImportRiskPrompt(request: wrongChoices, candidate: candidate)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let tooLong = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(208)),
            operationID: candidate.operation.operationID,
            attemptID: candidate.operation.attemptID,
            generations: candidate.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(
                uptimeNanoseconds: candidate.deadline.instant.uptimeNanoseconds + 1
            )),
            choices: [.approve, .reject]
        )
        XCTAssertThrowsError(try IdentityImportRiskPrompt(request: tooLong, candidate: candidate)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testDecisionAdapterWithoutImportRiskPresentationFailsClosed() async throws {
        let fixture = try Fixture()
        let candidate = try fixture.candidate()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Fixture.uuid(209)),
            operationID: candidate.operation.operationID,
            attemptID: candidate.operation.attemptID,
            generations: candidate.generations,
            deadline: MonotonicDeadline(instant: candidate.deadline.instant),
            choices: [.approve, .reject]
        )
        let prompt = try IdentityImportRiskPrompt(request: request, candidate: candidate)
        let adapter: any DecisionPort = LegacyDecisionAdapter()

        do {
            _ = try await adapter.request(prompt, interaction: .foreground)
            XCTFail("An adapter that cannot disclose the exact import risk set must fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.operationID, request.operationID)
            XCTAssertEqual(failure.attemptID, request.attemptID)
        }
    }

    func testCandidateAuthorizationAndOwnerApprovedBatchBindCandidateRevisionAndCAS() throws {
        let fixture = try Fixture()
        let candidate = try fixture.candidate()
        let authorization = fixture.authorization(candidate: candidate)
        XCTAssertNoThrow(try authorization.validate(candidate: candidate, at: fixture.now))
        let batch = try OwnerApprovedIdentityBatch(
            id: Fixture.uuid(90),
            candidate: candidate,
            authorization: authorization,
            at: fixture.now,
            destinationReport: fixture.report(revision: (authorization.expectedIdentityRevision?.rawValue ?? 0) + 1)
        )
        XCTAssertNoThrow(try batch.validate(candidate: candidate, authorization: authorization, at: fixture.now))
        XCTAssertEqual(batch.expectedIdentityRevision, authorization.expectedIdentityRevision)
        XCTAssertEqual(batch.stagedKey, candidate.stagedKey)
        XCTAssertEqual(batch.generations, candidate.generations)
        XCTAssertNil(batch.destinationReport.generations.session)
        XCTAssertEqual(batch.destinationReport.generations.account, candidate.generations.account)
        XCTAssertEqual(batch.destinationReport.generations.team, candidate.generations.team)

        let wrongRevision = try IdentityCandidate(
            id: candidate.id,
            revision: IdentityCandidateRevision(rawValue: 2),
            operation: candidate.operation,
            scope: candidate.scope,
            generations: candidate.generations,
            signingKey: candidate.signingKey,
            stagedKey: candidate.stagedKey,
            validity: candidate.validity,
            origin: candidate.origin,
            deadline: candidate.deadline
        )
        XCTAssertThrowsError(try authorization.validate(candidate: wrongRevision, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let staleCASRevision = try IdentityRevision(rawValue: 8)
        let staleCAS = fixture.authorization(candidate: candidate, expectedRevision: staleCASRevision)
        XCTAssertNotEqual(staleCAS.expectedIdentityRevision, batch.expectedIdentityRevision)
        XCTAssertThrowsError(try batch.validate(candidate: candidate, authorization: staleCAS, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let rejected = fixture.authorization(candidate: candidate, approval: false)
        XCTAssertThrowsError(try rejected.validate(candidate: candidate, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        XCTAssertThrowsError(try authorization.validate(
            candidate: candidate,
            at: MonotonicInstant(uptimeNanoseconds: 900)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(batch.description.contains(candidate.stagedKey.id.uuidString))
        XCTAssertFalse(batch.debugDescription.contains(candidate.signingKey.publicKeyFingerprint.digest.hex))
        XCTAssertFalse(isCodable(IdentityCandidate.self))
        XCTAssertFalse(isCodable(OwnerApprovedIdentityBatch.self))
    }

    func testExternalFakePreservesLastGoodReportAcrossFailureAndCancellation() async throws {
        let fixture = try Fixture()
        let initial = try fixture.report()
        let port = IdentityPortFake(fixture: fixture, lastGood: initial)
        let wrongIdentity = IdentityID(rawValue: Fixture.uuid(99))

        do {
            _ = try await port.inspect(wrongIdentity, policy: fixture.policy)
            XCTFail("A report for another identity must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterStaleRead = await port.lastGoodReport()
        XCTAssertEqual(afterStaleRead, initial)

        let cancellation = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await port.importCandidate(fixture.protectedInput())
                return nil as Failure?
            } catch let failure as Failure {
                return failure
            } catch {
                return nil as Failure?
            }
        }.value
        XCTAssertEqual(cancellation?.code, .cancelled)
        let afterCancellation = await port.lastGoodReport()
        XCTAssertEqual(afterCancellation, initial)
    }

    func testExternalFakeConformsAcrossAllAcceptedOperations() async throws {
        let fixture = try Fixture()
        let initial = try fixture.report()
        let port: any IdentitiesPort = IdentityPortFake(fixture: fixture, lastGood: initial)

        let acquisition = try fixture.acquisition()
        let signingSession = try fixture.session(purpose: .signingIdentity)
        let acquired = try await port.acquire(acquisition, session: signingSession)
        XCTAssertEqual(acquired, fixture.identityID)
        let lease = try await port.resolve(fixture.selection(), context: fixture.context())
        let expectedSelection = try fixture.selection()
        XCTAssertEqual(lease.selection, expectedSelection)
        let inspected = try await port.inspect(fixture.identityID, policy: fixture.policy)
        XCTAssertEqual(inspected, initial)

        let effect = fixture.effect()
        let receipt = try await port.revoke(fixture.identityID, session: signingSession, effect: effect)
        XCTAssertEqual(receipt.certainty, .confirmed)
        let candidate = try await port.importCandidate(fixture.protectedInput())
        let authorization = fixture.authorization(candidate: candidate)
        let batch = try await port.stageTransfer(candidate, authorization: authorization)
        XCTAssertEqual(batch.candidateID, candidate.id)
        let committedID = try await port.commit(candidate, authorization: authorization)
        XCTAssertEqual(committedID, fixture.identityID)

        let destination = try fixture.destinationRequest(purpose: .portableExport)
        let admission = IdentityProtectedDestinationAdmission(id: Fixture.uuid(96), request: destination)
        let transfer = try IdentityProtectedTransferRequest(
            approval: fixture.approval(for: admission),
            protection: fixture.exportProtection(destination: destination.destination, recipient: destination.recipientID)
        )
        XCTAssertEqual(transfer.identity.identityID, fixture.identityID)
        XCTAssertEqual(transfer.protection.format, .pkcs12Identity)
        XCTAssertFalse(transfer.description.contains(destination.identity.identityID.rawValue.uuidString))
    }
}

private struct Fixture: Sendable {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = Self.accountID(2)
    let teamID = AppleTeamID(rawValue: "TEAM-ABC")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let sessionGeneration = SessionGeneration(rawValue: 5)
    let teamGeneration = TeamGeneration(rawValue: 7)
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Self.uuid(4)),
        attemptID: AttemptID(rawValue: Self.uuid(5))
    )
    let identityID = IdentityID(rawValue: Self.uuid(6))
    let effectID = EffectID(rawValue: Self.uuid(7))
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 900))
    let sessionDeadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
    let wallNow = Date(timeIntervalSince1970: 1_700_000_000)
    let priorDigest = try! SHA256Digest(hex: String(repeating: "a", count: 64))
    let desiredDigest = try! SHA256Digest(hex: String(repeating: "b", count: 64))

    var accountTeam: AccountTeamKey { AccountTeamKey(accountID: accountID, appleTeamID: teamID) }
    var keyGenerations: ContextGenerations { ContextGenerations(account: accountGeneration, team: teamGeneration) }
    var otherKeyGenerations: ContextGenerations { ContextGenerations(account: accountGeneration, team: TeamGeneration(rawValue: 99)) }
    var otherGenerations: ContextGenerations {
        ContextGenerations(account: accountGeneration, session: sessionGeneration, team: TeamGeneration(rawValue: 99))
    }
    var otherOperation: OperationIdentity {
        OperationIdentity(operationID: operation.operationID, attemptID: AttemptID(rawValue: Self.uuid(70)))
    }
    var otherScope: AccountTeamScope {
        get throws { try teamScope(account: Self.accountID(71), teamGeneration: 99) }
    }
    var certificateID: CertificateID { CertificateID(digest: digest("c")) }
    var policy: IdentityPolicy {
        get throws {
            try IdentityPolicy(
                use: .appleService,
                requiresTrustedIssuer: true,
                requiresPositiveRevocationEvidence: true,
                maximumRevocationEvidenceAgeSeconds: 86_400
            )
        }
    }

    init() throws {}

    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func accountID(_ value: UInt8) -> AccountID { AccountID(rawValue: uuid(value)) }

    func digest(_ byte: String) -> SHA256Digest {
        try! SHA256Digest(hex: String(repeating: byte, count: 64))
    }

    func teamScope(
        account: AccountID? = nil,
        teamGeneration: UInt64 = 7,
        team: AppleTeamID? = nil,
        includeSessionGeneration: Bool = true
    ) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: installationID,
            accountID: account ?? accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: includeSessionGeneration ? sessionGeneration : nil,
            teamID: team ?? teamID,
            teamGeneration: TeamGeneration(rawValue: teamGeneration)
        )
    }

    func context(
        account: AccountID? = nil,
        teamGeneration: UInt64 = 7,
        includeSessionGeneration: Bool = true
    ) throws -> FrozenContext {
        let ownerAccount = account ?? accountID
        let scope = try Scope(
            installationID: installationID,
            accountID: ownerAccount,
            teamID: teamID
        )
        let generations = ContextGenerations(
            account: accountGeneration,
            session: includeSessionGeneration ? sessionGeneration : nil,
            team: TeamGeneration(rawValue: teamGeneration)
        )
        return try FrozenContext(
            operationID: operation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: wallNow.addingTimeInterval(60)),
            interactionPolicy: .foreground
        )
    }

    func session(
        scope: AccountTeamScope? = nil,
        purpose: ApplePurpose,
        deadline: MonotonicDeadline? = nil
    ) throws -> SessionLease {
        let resolvedScope = try scope ?? teamScope()
        let credentialScope = try Scope(installationID: installationID, accountID: resolvedScope.accountID)
        let credential = SecretRef(
            id: Self.uuid(8),
            owner: .accounts,
            purpose: .accountCredential,
            scope: credentialScope,
            generations: ContextGenerations(
                account: resolvedScope.generations.account,
                session: resolvedScope.generations.session
            ),
            protectionClass: .accountCredential
        )
        let reference = SessionReference(
            sessionID: SessionID(rawValue: Self.uuid(9)),
            accountID: resolvedScope.accountID,
            accountGeneration: resolvedScope.generations.account!,
            sessionGeneration: resolvedScope.generations.session!,
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "synthetic"),
                revision: ProviderConfigurationRevision(rawValue: 1)
            )
        )
        return try SessionLease(
            leaseID: Self.uuid(10),
            reference: reference,
            scope: resolvedScope,
            purpose: purpose,
            credentialReference: credential,
            deadline: deadline ?? sessionDeadline,
            issuedAt: now
        )
    }

    func signingKey(certificate: String = "c", publicKey: String = "d") -> SigningIdentityKey {
        SigningIdentityKey(
            certificateID: CertificateID(digest: digest(certificate)),
            keyID: KeyID(rawValue: Self.uuid(11)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest(publicKey)),
            accountTeam: accountTeam
        )
    }

    func selection(policy: IdentityPolicy? = nil) throws -> IdentitySelection {
        try IdentitySelection(
            identityID: identityID,
            signingKey: signingKey(),
            keyOwner: .team(accountTeam),
            keyGenerations: keyGenerations,
            policy: policy ?? self.policy
        )
    }

    func keyReference(
        owner: ProtectedValueOwner = .identities,
        purpose: ProtectedValuePurpose = .signingKey,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil
    ) -> SecretRef {
        SecretRef(
            id: Self.uuid(12),
            owner: owner,
            purpose: purpose,
            scope: scope ?? (try! teamScope()).scope,
            generations: generations ?? keyGenerations,
            protectionClass: purpose == .signingKey ? .signingKey : .transferMaterial
        )
    }

    func signingLease(
        selection: IdentitySelection,
        context: FrozenContext,
        keyReference: SecretRef? = nil,
        deadline: MonotonicDeadline? = nil
    ) throws -> SigningLease {
        try SigningLease(
            selection: selection,
            keyReference: keyReference ?? self.keyReference(),
            operation: operation,
            context: context,
            deadline: deadline ?? self.deadline,
            issuedAt: now
        )
    }

    func report(
        correspondence: IdentityKeyCorrespondence = .verified,
        issuerTrust: IdentityIssuerTrust = .trusted,
        revocationStatus: CertificateRevocationStatus = .good,
        revocationObservedAt: Date? = nil,
        keyAvailability: IdentityKeyAvailability = .available,
        lifecycleStatus: IdentityLifecycleStatus = .active,
        revision: UInt64 = 1
    ) throws -> IdentityReport {
        let validity = try CertificateValidity(
            notBefore: wallNow.addingTimeInterval(-10_000),
            notAfter: wallNow.addingTimeInterval(100_000)
        )
        let membership = try IdentityProfileMembership(
            status: .present,
            profileIDs: [ProfileID(digest: digest("e"))]
        )
        let observedAt = revocationObservedAt ?? wallNow.addingTimeInterval(-60)
        let revocation = try CertificateRevocationEvidence(
            status: revocationStatus,
            evidenceLevel: revocationStatus == .good || revocationStatus == .revoked ? .serviceAcknowledged : nil,
            observedAt: revocationStatus == .good || revocationStatus == .revoked ? observedAt : nil
        )
        let currentScope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID
        )
        let key = signingKey()
        let certificate = try CertificateMetadata(
            certificateID: key.certificateID,
            publicKeyFingerprint: key.publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=byStore Test"),
            issuer: try CertificateDistinguishedName(rawValue: "CN=Apple Development Synthetic"),
            teamClaim: accountTeam,
            remoteCertificateID: AppleResourceID(rawValue: "certificate-1"),
            validity: validity,
            issuerTrust: issuerTrust,
            revocation: revocation
        )
        return try IdentityReport(
            identityID: identityID,
            signingKey: key,
            keyOwner: .team(accountTeam),
            scope: currentScope,
            generations: keyGenerations,
            revision: try IdentityRevision(rawValue: revision),
            lifecycleStatus: lifecycleStatus,
            keyAvailability: keyAvailability,
            keyCorrespondence: correspondence,
            certificate: certificate,
            profileMembership: membership,
            observedAt: wallNow
        )
    }

    func acquisition(keyOwner: KeyOwnerScope? = nil, deadline: MonotonicDeadline? = nil) throws -> IdentityAcquisition {
        try IdentityAcquisition(
            operation: operation,
            scope: teamScope(),
            keyOwner: keyOwner ?? .team(accountTeam),
            deadline: deadline ?? self.deadline
        )
    }

    func effectPrecondition() throws -> IdentityEffectPrecondition {
        try IdentityEffectPrecondition(
            operation: operation,
            effectID: effectID,
            identityID: identityID,
            signingKey: signingKey(),
            scope: teamScope(),
            revision: IdentityRevision(rawValue: 1),
            priorStateDigest: priorDigest,
            desiredStateDigest: desiredDigest,
            deadline: deadline
        )
    }

    func effect(
        attempt: AttemptID? = nil,
        subjects: [EvidenceSubjectID]? = nil,
        priorDigest: SHA256Digest? = nil,
        scope: Scope? = nil,
        kind: OperationEffectKind = .portalMutation,
        requiresObservation: Bool = true
    ) -> EffectIntent {
        OperationEffectIntent(
            operationID: operation.operationID,
            effectID: effectID,
            attemptID: attempt ?? operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: desiredDigest),
            kind: kind,
            scope: scope ?? (try! teamScope()).scope,
            generations: (try! teamScope()).generations,
            subjectIDs: subjects ?? [.team(accountTeam), .certificate(certificateID)],
            desiredDigest: desiredDigest,
            priorDigest: priorDigest ?? self.priorDigest,
            deadline: deadline,
            requiresObservation: requiresObservation
        )
    }

    func identityReceipt(
        effect: EffectIntent,
        certainty: EffectCertainty,
        outcome: IdentityRevocationOutcome
    ) throws -> IdentityReceipt {
        try IdentityReceipt(
            precondition: effectPrecondition(),
            effect: effect,
            effectReceipt: EffectReceipt(
                operationID: effect.operationID,
                effectID: effect.effectID,
                scope: effect.scope,
                generations: effect.generations,
                subjectIDs: effect.subjectIDs,
                recordedAt: wallNow,
                certainty: certainty,
                evidence: RedactedEvidence(
                    level: certainty == .confirmed ? .independentlyObserved : .claim,
                    expectedDigest: effect.desiredDigest,
                    actualDigest: certainty == .confirmed ? effect.desiredDigest : nil
                )
            ),
            outcome: outcome
        )
    }

    func secretInput(
        issuer: ProtectedValueOwner = .appPresentation,
        consumer: ProtectedValueOwner = .identities,
        purpose: ProtectedValuePurpose = .signingKey,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        deadline: MonotonicDeadline? = nil
    ) -> SecretInput {
        SecretInput(
            id: Self.uuid(13),
            issuer: issuer,
            intendedConsumer: consumer,
            purpose: purpose,
            operation: operation ?? self.operation,
            scope: scope ?? (try! teamScope()).scope,
            generations: generations ?? (try! teamScope()).generations,
            deadline: deadline ?? self.deadline
        )
    }

    func protectedInput(
        material: SecretInput? = nil,
        password: SecretInput? = nil,
        maximumByteCount: Int = 2_048,
        deadline: MonotonicDeadline? = nil
    ) throws -> ProtectedIdentityInput {
        try ProtectedIdentityInput(
            operation: operation,
            scope: teamScope().scope,
            generations: teamScope().generations,
            material: material ?? secretInput(),
            password: password,
            format: .pkcs12,
            maximumByteCount: maximumByteCount,
            deadline: deadline ?? self.deadline
        )
    }

    func candidate(deadline: MonotonicDeadline? = nil) throws -> IdentityCandidate {
        try IdentityCandidate(
            id: Self.uuid(14),
            revision: IdentityCandidateRevision(rawValue: 1),
            operation: operation,
            scope: teamScope().scope,
            generations: teamScope().generations,
            signingKey: signingKey(),
            stagedKey: keyReference(generations: teamScope().generations),
            importEvidence: IdentityImportEvidence(
                inputDigest: digest("a"),
                risks: [.missingMacData, .plaintextKeyBag, .emptyPassword]
            ),
            validity: CertificateValidity(
                notBefore: wallNow.addingTimeInterval(-10_000),
                notAfter: wallNow.addingTimeInterval(100_000)
            ),
            origin: .imported,
            deadline: deadline ?? self.deadline
        )
    }

    func authorization(
        candidate: IdentityCandidate,
        approval: Bool = true,
        expectedRevision: IdentityRevision? = try? IdentityRevision(rawValue: 3),
        deadline: MonotonicDeadline? = nil,
        inputDigest: SHA256Digest? = nil,
        decisionID: DecisionID? = nil,
        acknowledgementDecisionID: DecisionID? = nil,
        risks: Set<IdentityImportRisk>? = nil
    ) -> ImportAuthorization {
        let selectedDecision = decisionID ?? DecisionID(rawValue: Self.uuid(16))
        let evidence = candidate.importEvidence
        let acknowledgement: IdentityImportRiskAcknowledgement?
        if let evidence, let risks = risks ?? Optional(evidence.risks), !risks.isEmpty {
            acknowledgement = try? IdentityImportRiskAcknowledgement(
                decisionID: acknowledgementDecisionID ?? selectedDecision,
                inputDigest: inputDigest ?? evidence.inputDigest,
                operation: candidate.operation,
                candidateID: candidate.id,
                candidateRevision: candidate.revision,
                scope: candidate.scope,
                generations: candidate.generations,
                risks: risks,
                deadline: deadline ?? self.deadline
            )
        } else {
            acknowledgement = nil
        }
        return ImportAuthorization(
            authorizationID: Self.uuid(15),
            decisionID: selectedDecision,
            operation: candidate.operation,
            candidateID: candidate.id,
            candidateRevision: candidate.revision,
            scope: candidate.scope,
            generations: candidate.generations,
            keyOwner: .team(accountTeam),
            explicitApproval: approval,
            expectedIdentityRevision: expectedRevision,
            deadline: deadline ?? self.deadline,
            riskAcknowledgement: acknowledgement
        )
    }

    func exportProtection() -> ExportProtection {
        exportProtection(destination: .documentPicker, recipient: Self.uuid(17))
    }

    func exportProtection(
        destination: ExportProtection.Destination,
        recipient: UUID,
        purpose: ProtectedValuePurpose = .identityExport
    ) -> ExportProtection {
        ExportProtection(
            owner: .identities,
            purpose: purpose,
            recipientID: recipient,
            destination: destination,
            format: .pkcs12Identity,
            mode: .encrypted,
            explicitConsent: true,
            requiresPassphrase: false,
            passphrase: nil
        )
    }

    func identityReference() throws -> IdentityReference {
        let report = try report(revision: 3)
        return try IdentityReference(
            identityID: identityID,
            scope: report.scope,
            generations: report.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 9),
            identityRevision: report.revision
        )
    }

    func destinationRequest(
        purpose: IdentityProtectedTransferPurpose,
        destination: ExportProtection.Destination = .documentPicker,
        recipient: UUID = Self.uuid(17)
    ) throws -> IdentityProtectedDestinationRequest {
        try IdentityProtectedDestinationRequest(
            identity: identityReference(),
            operation: operation,
            purpose: purpose,
            destination: destination,
            recipientID: recipient,
            deadline: deadline
        )
    }

    func decisionRequest(for admission: IdentityProtectedDestinationAdmission) throws -> DecisionRequest {
        try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(30)),
            operationID: admission.request.operation.operationID,
            attemptID: admission.request.operation.attemptID,
            generations: admission.request.identity.generations,
            deadline: admission.request.deadline,
            choices: [.approve, .reject]
        )
    }

    func decisionAnswer(for request: DecisionRequest, choice: DecisionChoice = .approve) -> DecisionAnswer {
        DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: choice
        )
    }

    func approval(for admission: IdentityProtectedDestinationAdmission) throws -> IdentityProtectedTransferApproval {
        let request = try decisionRequest(for: admission)
        return try IdentityProtectedTransferApproval(
            admission: admission,
            decisionRequest: request,
            answer: decisionAnswer(for: request)
        )
    }
}

private actor IdentityPortFake: IdentitiesPort {
    private let fixture: Fixture
    private var lastGood: IdentityReport

    init(fixture: Fixture, lastGood: IdentityReport) {
        self.fixture = fixture
        self.lastGood = lastGood
    }

    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID {
        try request.validate(session: session, at: fixture.now)
        return fixture.identityID
    }

    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease {
        try selection.validate(context: context)
        return try fixture.signingLease(selection: selection, context: context)
    }

    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport {
        if Task.isCancelled {
            throw Failure(
                classification: FailureClassification(
                    domain: .cancellation,
                    code: .cancelled,
                    phase: .observing,
                    retry: .newAttempt,
                    effectCertainty: .cancelled,
                    recoveryAction: .startNewAttempt
                ),
                operationID: fixture.operation.operationID,
                attemptID: fixture.operation.attemptID,
                scope: lastGood.scope
            )
        }
        guard id == lastGood.identityID else {
            throw Failure(
                classification: FailureClassification(
                    domain: .authorization,
                    code: .staleGeneration,
                    phase: .inspected,
                    retry: .newAttempt,
                    effectCertainty: .unavailable,
                    recoveryAction: .startNewAttempt
                ),
                operationID: fixture.operation.operationID,
                attemptID: fixture.operation.attemptID,
                scope: lastGood.scope
            )
        }
        try policy.validate(lastGood, at: fixture.wallNow)
        return lastGood
    }

    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt {
        guard id == fixture.identityID else { throw Failure(classification: FailureClassification(
            domain: .authorization,
            code: .staleGeneration,
            phase: .validating,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .startNewAttempt
        )) }
        let precondition = try fixture.effectPrecondition()
        try precondition.validate(session: session, effect: effect, at: fixture.now)
        return try fixture.identityReceipt(effect: effect, certainty: .confirmed, outcome: .revoked)
    }

    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        try input.validate(at: fixture.now)
        return try fixture.candidate()
    }

    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch {
        try OwnerApprovedIdentityBatch(
            id: Fixture.uuid(90),
            candidate: candidate,
            authorization: authorization,
            at: fixture.now,
            destinationReport: try fixture.report(revision: (authorization.expectedIdentityRevision?.rawValue ?? 0) + 1)
        )
    }

    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID {
        try authorization.validate(candidate: candidate, at: fixture.now)
        return fixture.identityID
    }

    func lastGoodReport() -> IdentityReport { lastGood }
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private struct LegacyDecisionAdapter: DecisionPort {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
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
}

private func isCodable<T>(_ type: T.Type) -> Bool {
    type is any Codable.Type
}
