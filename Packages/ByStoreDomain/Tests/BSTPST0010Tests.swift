import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTPST0010Tests: XCTestCase {
    func testSecretInputValidatesExactOwnerPurposeAttemptScopeGenerationAndExpiry() throws {
        let fixture = try Fixture()
        let input = fixture.input()

        XCTAssertNoThrow(try fixture.validate(input))
        XCTAssertThrowsError(try input.validate(
            issuer: .accounts,
            consumer: .accounts,
            purpose: .accountChallenge,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try input.validate(
            issuer: .appPresentation,
            consumer: .pairing,
            purpose: .accountChallenge,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try input.validate(
            issuer: .appPresentation,
            consumer: .accounts,
            purpose: .providerChallenge,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.validate(input, operation: fixture.otherOperation)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, operation: fixture.otherAttempt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, scope: fixture.otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, generations: fixture.otherGenerations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertNoThrow(try fixture.validate(input, at: MonotonicInstant(uptimeNanoseconds: 199)))
        XCTAssertThrowsError(try fixture.validate(input, at: MonotonicInstant(uptimeNanoseconds: 200))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.validate(input, at: MonotonicInstant(uptimeNanoseconds: 201))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testProtectedTransferInputBindsTransferPurposeAndFrozenContext() throws {
        let fixture = try Fixture()
        let input = try fixture.protectedTransferInput()

        XCTAssertEqual(input.id, Fixture.uuid(29))
        XCTAssertEqual(input.operation, fixture.operation)
        XCTAssertEqual(input.scope, fixture.scope)
        XCTAssertEqual(input.generations, fixture.generations)
        XCTAssertEqual(input.deadline, fixture.deadline)
        XCTAssertNoThrow(try fixture.validate(input))
        requireSendable(input)
        XCTAssertFalse(isEncodable(input))
        XCTAssertFalse(input.description.contains(input.id.uuidString))
        XCTAssertFalse(input.debugDescription.contains(input.id.uuidString))

        XCTAssertThrowsError(try ProtectedTransferInput(input: fixture.input(
            id: Fixture.uuid(30), consumer: .accounts, purpose: .accountChallenge
        ))) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try ProtectedTransferInput(input: fixture.input(
            id: Fixture.uuid(31), consumer: .accountTransfer, purpose: .providerState
        ))) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try ProtectedTransferInput(input: fixture.input(
            id: Fixture.uuid(32), issuer: .accounts, consumer: .accountTransfer, purpose: .accountTransfer
        ))) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        XCTAssertThrowsError(try fixture.validate(input, operation: fixture.otherOperation)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, operation: fixture.otherAttempt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, scope: fixture.otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(input, generations: fixture.otherGenerations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertNoThrow(try fixture.validate(input, at: MonotonicInstant(uptimeNanoseconds: 199)))
        XCTAssertThrowsError(try fixture.validate(input, at: MonotonicInstant(uptimeNanoseconds: 200))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testProtectedTransferInputReportsCancellationWithoutClaimingOrExposingInput() async throws {
        let fixture = try Fixture()
        let input = try fixture.protectedTransferInput()
        let failureCode = await Task.detached { () -> FailureCode? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try input.validate(
                    operation: fixture.operation,
                    scope: fixture.scope,
                    generations: fixture.generations,
                    at: fixture.now
                )
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }.value

        XCTAssertEqual(failureCode, .cancelled)
    }

    func testSecretRefIsScopedMetadataAndRejectsOwnerPurposeProtectionAndContextReuse() throws {
        let fixture = try Fixture()
        let reference = fixture.secretRef()
        XCTAssertNoThrow(try fixture.validate(reference))

        XCTAssertThrowsError(try fixture.validate(reference, owner: .pairing)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(reference, purpose: .signingKey)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(reference, protectionClass: .signingKey)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(reference, scope: fixture.otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(reference, generations: fixture.otherGenerations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let encoded = try JSONEncoder().encode(reference)
        XCTAssertEqual(try JSONDecoder().decode(SecretRef.self, from: encoded), reference)
        let persistedMetadata = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(persistedMetadata.contains(reference.id.uuidString))
        XCTAssertFalse(reference.description.contains(reference.id.uuidString))
        XCTAssertFalse(reference.debugDescription.contains(reference.id.uuidString))
    }

    func testExportProtectionRequiresConsentAndValidatesPassphraseBinding() throws {
        let fixture = try Fixture()
        let protection = fixture.protection()
        XCTAssertNoThrow(try fixture.validate(protection))

        XCTAssertThrowsError(try fixture.validate(fixture.protection(consent: false))) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        XCTAssertThrowsError(try fixture.validate(fixture.protection(requiresPassphrase: true, passphrase: nil))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fixture.protection(passphrase: fixture.input(purpose: .accountChallenge)))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fixture.protection(mode: .sanitized))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fixture.protection(owner: .pairing))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fixture.protection(format: .pairingRecord))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let diagnostics = fixture.protection(
            owner: .diagnostics,
            purpose: .diagnosticsExport,
            format: .diagnosticsArchive,
            mode: .sanitized,
            requiresPassphrase: false,
            passphrase: nil
        )
        XCTAssertNoThrow(try diagnostics.validate(
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            at: fixture.now
        ))
    }

    func testExportLeaseBindsExactHandoffPolicyScopeAttemptAndExpiry() throws {
        let fixture = try Fixture()
        let protection = fixture.protection(
            requiresPassphrase: true,
            passphrase: fixture.input(consumer: .identities, purpose: .exportPassphrase)
        )
        let lease = try fixture.exportLease(protection: protection)

        XCTAssertNoThrow(try fixture.validate(lease, protection: protection))
        XCTAssertThrowsError(try fixture.validate(lease, protection: protection, handoffID: Fixture.uuid(88))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(lease, protection: fixture.protection(recipientID: Fixture.uuid(89)))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(lease, protection: protection, operation: fixture.otherOperation)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(lease, protection: protection, operation: fixture.otherAttempt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(lease, protection: protection, scope: fixture.otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(lease, protection: protection, generations: fixture.otherGenerations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertNoThrow(try fixture.validate(
            lease,
            protection: protection,
            at: MonotonicInstant(uptimeNanoseconds: 179)
        ))
        XCTAssertThrowsError(try fixture.validate(
            lease,
            protection: protection,
            at: MonotonicInstant(uptimeNanoseconds: 180)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try fixture.validate(
            lease,
            protection: protection,
            at: MonotonicInstant(uptimeNanoseconds: 181)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(lease.description.contains(lease.id.uuidString))
        XCTAssertFalse(lease.debugDescription.contains(lease.stagedOutputID.uuidString))
    }

    func testFileScopeRestrictsActionsOwnerContextAndLifetime() throws {
        let fixture = try Fixture()
        let fileScope = try fixture.fileScope(actions: [.read, .delete])

        XCTAssertNoThrow(try fixture.validate(fileScope, action: .read))
        XCTAssertNoThrow(try fixture.validate(fileScope, action: .delete))
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .write)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .read, owner: .backup)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .read, operation: fixture.otherAttempt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .read, scope: fixture.otherScope)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .read, generations: fixture.otherGenerations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.fileScope(actions: [])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.validate(fileScope, action: .read, at: MonotonicInstant(uptimeNanoseconds: 200))) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(fileScope.description.contains(fileScope.rootID.uuidString))
    }

    func testDeleteAuthorizationUsesTypedSubjectExpectedRevisionAndOwner() throws {
        let fixture = try Fixture()
        let pairing = DeleteAuthorization.Target.pairing(fixture.pairingIdentity, expectedRevision: 4)
        let authorization = try fixture.deleteAuthorization(target: pairing, owner: .pairing)

        XCTAssertNoThrow(try fixture.validate(authorization, target: pairing, currentRevision: 4, owner: .pairing))
        XCTAssertThrowsError(try fixture.validate(authorization, target: pairing, currentRevision: 5, owner: .pairing)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(
            authorization,
            target: .pairing(fixture.otherPairingIdentity, expectedRevision: 4),
            currentRevision: 4,
            owner: .pairing
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.deleteAuthorization(target: pairing, owner: .backup)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let backup = DeleteAuthorization.Target.backup(fixture.backupID, expectedRevision: 7)
        let backupAuthorization = try fixture.deleteAuthorization(target: backup, owner: .backup)
        XCTAssertNoThrow(try fixture.validate(backupAuthorization, target: backup, currentRevision: 7, owner: .backup))
        XCTAssertThrowsError(try fixture.validate(backupAuthorization, target: backup, currentRevision: 8, owner: .backup)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(
            authorization,
            target: pairing,
            currentRevision: 4,
            owner: .pairing,
            operation: fixture.otherAttempt
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.validate(
            authorization,
            target: pairing,
            currentRevision: 4,
            owner: .pairing,
            at: MonotonicInstant(uptimeNanoseconds: 200)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertFalse(authorization.description.contains(authorization.id.uuidString))
    }

    func testTransientCapabilitiesAreNotCodableAndAllValuesAreSendable() throws {
        let fixture = try Fixture()
        let input = fixture.input()
        let protection = fixture.protection()
        let lease = try fixture.exportLease(protection: protection)
        let fileScope = try fixture.fileScope(actions: [.read])
        let deletion = try fixture.deleteAuthorization(
            target: .pairing(fixture.pairingIdentity, expectedRevision: 1),
            owner: .pairing
        )

        requireSendable(input)
        requireSendable(fixture.secretRef())
        requireSendable(protection)
        requireSendable(lease)
        requireSendable(fileScope)
        requireSendable(deletion)

        XCTAssertTrue(isEncodable(fixture.secretRef()))
        XCTAssertFalse(isEncodable(input))
        XCTAssertFalse(isEncodable(protection))
        XCTAssertFalse(isEncodable(lease))
        XCTAssertFalse(isEncodable(fileScope))
        XCTAssertFalse(isEncodable(deletion))
        XCTAssertFalse(input.description.contains(input.id.uuidString))
        XCTAssertFalse(input.debugDescription.contains(input.id.uuidString))
        XCTAssertFalse(protection.description.contains(Fixture.uuid(22).uuidString))
        XCTAssertFalse(protection.debugDescription.contains(Fixture.uuid(22).uuidString))
    }

    func testSyntheticAuthorityRejectsConcurrentReuseCancellationAndExpiry() async throws {
        let fixture = try Fixture()
        let authority = SyntheticClaimAuthority()
        let input = fixture.input()
        await authority.register(input.id)

        let outcomes = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await authority.claim(
                        input,
                        operation: fixture.operation,
                        scope: fixture.scope,
                        generations: fixture.generations,
                        at: fixture.now
                    )
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                do {
                    try await authority.claim(
                        input,
                        operation: fixture.operation,
                        scope: fixture.scope,
                        generations: fixture.generations,
                        at: fixture.now
                    )
                    return true
                } catch {
                    return false
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        let inputResourceRemains = await authority.hasResource(input.id)
        XCTAssertFalse(inputResourceRemains)

        let protection = fixture.protection(
            requiresPassphrase: true,
            passphrase: fixture.input(
                id: Fixture.uuid(93),
                consumer: .identities,
                purpose: .exportPassphrase
            )
        )
        let lease = try fixture.exportLease(protection: protection)
        await authority.register(lease.id)
        let leaseOutcomes = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await authority.claim(
                        lease,
                        protection: protection,
                        handoffID: lease.handoffID,
                        operation: fixture.operation,
                        scope: fixture.scope,
                        generations: fixture.generations,
                        at: fixture.now
                    )
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                do {
                    try await authority.claim(
                        lease,
                        protection: protection,
                        handoffID: lease.handoffID,
                        operation: fixture.operation,
                        scope: fixture.scope,
                        generations: fixture.generations,
                        at: fixture.now
                    )
                    return true
                } catch {
                    return false
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(leaseOutcomes.filter { $0 }.count, 1)
        let leaseResourceRemains = await authority.hasResource(lease.id)
        XCTAssertFalse(leaseResourceRemains)

        let cancelledLease = try fixture.exportLease(id: Fixture.uuid(96))
        await authority.register(cancelledLease.id)
        await authority.cancel(cancelledLease.id)
        do {
            try await authority.claim(
                cancelledLease,
                protection: fixture.protection(),
                handoffID: cancelledLease.handoffID,
                operation: fixture.operation,
                scope: fixture.scope,
                generations: fixture.generations,
                at: fixture.now
            )
            XCTFail("Cancelled export lease must not be claimable.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
        let cancelledLeaseResourceRemains = await authority.hasResource(cancelledLease.id)
        XCTAssertFalse(cancelledLeaseResourceRemains)

        let expiredLease = try fixture.exportLease(
            id: Fixture.uuid(97),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        )
        await authority.register(expiredLease.id)
        do {
            try await authority.claim(
                expiredLease,
                protection: fixture.protection(),
                handoffID: expiredLease.handoffID,
                operation: fixture.operation,
                scope: fixture.scope,
                generations: fixture.generations,
                at: MonotonicInstant(uptimeNanoseconds: 200)
            )
            XCTFail("Expired export lease must not be claimable.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded)
        }
        let expiredLeaseResourceRemains = await authority.hasResource(expiredLease.id)
        XCTAssertFalse(expiredLeaseResourceRemains)

        let cancelled = fixture.input(id: Fixture.uuid(91))
        await authority.register(cancelled.id)
        await authority.cancel(cancelled.id)
        do {
            try await authority.claim(
                cancelled,
                operation: fixture.operation,
                scope: fixture.scope,
                generations: fixture.generations,
                at: fixture.now
            )
            XCTFail("Cancelled input must not be claimable.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
        let cancelledResourceRemains = await authority.hasResource(cancelled.id)
        XCTAssertFalse(cancelledResourceRemains)

        let expired = fixture.input(id: Fixture.uuid(92))
        await authority.register(expired.id)
        do {
            try await authority.claim(
                expired,
                operation: fixture.operation,
                scope: fixture.scope,
                generations: fixture.generations,
                at: MonotonicInstant(uptimeNanoseconds: 200)
            )
            XCTFail("Expired input must not be claimable.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .deadlineExceeded)
        }
        let expiredResourceRemains = await authority.hasResource(expired.id)
        XCTAssertFalse(expiredResourceRemains)
    }

    private func requireSendable<T: Sendable>(_ value: T) {}

    private func isEncodable(_ value: Any) -> Bool {
        value is any Encodable
    }

    private struct Fixture: Sendable {
        let now = MonotonicInstant(uptimeNanoseconds: 100)
        let scope: Scope
        let generations: ContextGenerations
        let operation: OperationIdentity
        let pairingIdentity: PairingRecordIdentity
        let backupID: BackupID

        init() throws {
            scope = try Scope(
                installationID: InstallationID(rawValue: Self.uuid(1)),
                accountID: AccountID(rawValue: Self.uuid(2)),
                deviceID: DeviceID(rawValue: Self.uuid(3))
            )
            generations = ContextGenerations(
                account: AccountGeneration(rawValue: 7),
                device: DeviceGeneration(rawValue: 11),
                pairing: PairingGeneration(rawValue: 13)
            )
            operation = OperationIdentity(
                operationID: OperationID(rawValue: Self.uuid(4)),
                attemptID: AttemptID(rawValue: Self.uuid(5)),
                requestID: RequestID(rawValue: Self.uuid(6))
            )
            pairingIdentity = PairingRecordIdentity(
                recordID: PairingRecordID(rawValue: Self.uuid(7)),
                contentDigest: PairingRecordContentDigest(digest: try Self.digest(8))
            )
            backupID = BackupID(
                recordID: BackupRecordID(rawValue: Self.uuid(9)),
                manifestDigest: BackupManifestDigest(digest: try Self.digest(10))
            )
        }

        var deadline: MonotonicDeadline {
            MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        }

        var leaseDeadline: MonotonicDeadline {
            MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 180))
        }

        var otherOperation: OperationIdentity {
            OperationIdentity(operationID: OperationID(rawValue: Self.uuid(14)), attemptID: operation.attemptID)
        }

        var otherAttempt: OperationIdentity {
            OperationIdentity(operationID: operation.operationID, attemptID: AttemptID(rawValue: Self.uuid(15)))
        }

        var otherScope: Scope {
            get throws {
                try Scope(
                    installationID: scope.installationID,
                    accountID: AccountID(rawValue: Self.uuid(16)),
                    deviceID: scope.deviceID
                )
            }
        }

        var otherGenerations: ContextGenerations {
            ContextGenerations(account: AccountGeneration(rawValue: 8), device: generations.device, pairing: generations.pairing)
        }

        var otherPairingIdentity: PairingRecordIdentity {
            PairingRecordIdentity(
                recordID: PairingRecordID(rawValue: Self.uuid(17)),
                contentDigest: pairingIdentity.contentDigest
            )
        }

        func input(
            id: UUID = Self.uuid(20),
            issuer: ProtectedValueOwner = .appPresentation,
            consumer: ProtectedValueOwner = .accounts,
            purpose: ProtectedValuePurpose = .accountChallenge
        ) -> SecretInput {
            SecretInput(
                id: id,
                issuer: issuer,
                intendedConsumer: consumer,
                purpose: purpose,
                operation: operation,
                scope: scope,
                generations: generations,
                deadline: deadline
            )
        }

        func protectedTransferInput(id: UUID = Self.uuid(29)) throws -> ProtectedTransferInput {
            try ProtectedTransferInput(input: input(
                id: id,
                consumer: .accountTransfer,
                purpose: .accountTransfer
            ))
        }

        func validate(
            _ input: SecretInput,
            issuer: ProtectedValueOwner = .appPresentation,
            consumer: ProtectedValueOwner = .accounts,
            purpose: ProtectedValuePurpose = .accountChallenge,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try input.validate(
                issuer: issuer,
                consumer: consumer,
                purpose: purpose,
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        func validate(
            _ input: ProtectedTransferInput,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try input.validate(
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        func secretRef(
            owner: ProtectedValueOwner = .accounts,
            purpose: ProtectedValuePurpose = .accountCredential,
            protectionClass: SecretProtectionClass = .accountCredential
        ) -> SecretRef {
            SecretRef(
                id: Self.uuid(21),
                owner: owner,
                purpose: purpose,
                scope: scope,
                generations: generations,
                protectionClass: protectionClass
            )
        }

        func validate(
            _ reference: SecretRef,
            owner: ProtectedValueOwner = .accounts,
            purpose: ProtectedValuePurpose = .accountCredential,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            protectionClass: SecretProtectionClass = .accountCredential
        ) throws {
            try reference.validate(
                owner: owner,
                purpose: purpose,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                protectionClass: protectionClass
            )
        }

        func protection(
            owner: ProtectedValueOwner = .identities,
            purpose: ProtectedValuePurpose = .identityExport,
            recipientID: UUID = Self.uuid(22),
            destination: ExportProtection.Destination = .shareBridge,
            format: ExportProtection.Format = .pkcs12Identity,
            mode: ExportProtection.Mode = .encrypted,
            consent: Bool = true,
            requiresPassphrase: Bool = false,
            passphrase: SecretInput? = nil
        ) -> ExportProtection {
            ExportProtection(
                owner: owner,
                purpose: purpose,
                recipientID: recipientID,
                destination: destination,
                format: format,
                mode: mode,
                explicitConsent: consent,
                requiresPassphrase: requiresPassphrase,
                passphrase: passphrase
            )
        }

        func validate(
            _ protection: ExportProtection,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try protection.validate(
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        func exportLease(
            id: UUID = Self.uuid(23),
            protection: ExportProtection? = nil,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            deadline: MonotonicDeadline? = nil,
            issuedAt: MonotonicInstant? = nil
        ) throws -> ExportLease {
            try ExportLease(
                id: id,
                stagedOutputID: Self.uuid(24),
                rootID: Self.uuid(25),
                handoffID: Self.uuid(26),
                owner: .identities,
                protection: protection ?? self.protection(),
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                deadline: deadline ?? leaseDeadline,
                issuedAt: issuedAt ?? now
            )
        }

        func validate(
            _ lease: ExportLease,
            owner: ProtectedValueOwner = .identities,
            protection: ExportProtection? = nil,
            handoffID: UUID = Self.uuid(26),
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try lease.validate(
                owner: owner,
                protection: protection ?? self.protection(),
                handoffID: handoffID,
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        func fileScope(
            actions: Set<FileAction>,
            deadline: MonotonicDeadline? = nil
        ) throws -> FileScope {
            try FileScope(
                rootID: Self.uuid(27),
                owner: .pairing,
                operation: operation,
                scope: scope,
                generations: generations,
                allowedActions: actions,
                deadline: deadline ?? self.deadline
            )
        }

        func validate(
            _ fileScope: FileScope,
            action: FileAction,
            owner: ProtectedValueOwner = .pairing,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try fileScope.validate(
                action: action,
                owner: owner,
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        func deleteAuthorization(
            target: DeleteAuthorization.Target,
            owner: ProtectedValueOwner
        ) throws -> DeleteAuthorization {
            try DeleteAuthorization(
                id: Self.uuid(28),
                target: target,
                owner: owner,
                operation: operation,
                scope: scope,
                generations: generations,
                deadline: deadline
            )
        }

        func validate(
            _ authorization: DeleteAuthorization,
            target: DeleteAuthorization.Target,
            currentRevision: UInt64,
            owner: ProtectedValueOwner,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            at instant: MonotonicInstant? = nil
        ) throws {
            try authorization.validate(
                target: target,
                currentRevision: currentRevision,
                owner: owner,
                operation: operation ?? self.operation,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                at: instant ?? now
            )
        }

        static func uuid(_ suffix: UInt8) -> UUID {
            UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
        }

        static func digest(_ suffix: UInt8) throws -> SHA256Digest {
            try SHA256Digest(bytes: Data(repeating: suffix, count: 32))
        }
    }
}

private actor SyntheticClaimAuthority {
    private var resources = Set<UUID>()
    private var claimed = Set<UUID>()
    private var cancelled = Set<UUID>()

    func register(_ id: UUID) {
        resources.insert(id)
    }

    func claim(
        _ input: SecretInput,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard resources.contains(input.id), !cancelled.contains(input.id), !claimed.contains(input.id) else {
            throw Failure(classification: FailureClassification(
                domain: .security,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ))
        }
        do {
            try input.validate(
                issuer: .appPresentation,
                consumer: .accounts,
                purpose: .accountChallenge,
                operation: operation,
                scope: scope,
                generations: generations,
                at: now
            )
        } catch {
            resources.remove(input.id)
            cancelled.insert(input.id)
            throw error
        }
        claimed.insert(input.id)
        resources.remove(input.id)
    }

    func claim(
        _ lease: ExportLease,
        protection: ExportProtection,
        handoffID: UUID,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard resources.contains(lease.id), !cancelled.contains(lease.id), !claimed.contains(lease.id) else {
            throw Failure(classification: FailureClassification(
                domain: .security,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ))
        }
        do {
            try lease.validate(
                owner: protection.owner,
                protection: protection,
                handoffID: handoffID,
                operation: operation,
                scope: scope,
                generations: generations,
                at: now
            )
        } catch {
            resources.remove(lease.id)
            cancelled.insert(lease.id)
            throw error
        }
        claimed.insert(lease.id)
        resources.remove(lease.id)
    }

    func cancel(_ id: UUID) {
        cancelled.insert(id)
        resources.remove(id)
    }

    func hasResource(_ id: UUID) -> Bool {
        resources.contains(id)
    }
}
