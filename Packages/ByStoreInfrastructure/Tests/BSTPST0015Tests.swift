import Foundation
import CryptoKit
import Security
import XCTest
import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPST0015Tests: XCTestCase {
    func testRegisteredOwnerResolvesOnlyOnePersistedOperationHold() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 2, ownerInventory: .paged, ownerRevisionOffset: 1_000)
        let (firstView, firstQuery, firstPage) = try await prepared.journalPage()
        XCTAssertEqual(firstPage.entries.count, 2)
        guard case .complete = firstPage.end else { return XCTFail("Expected complete journal discovery") }

        let firstRequest = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: firstView.revision,
            attempt: fixture.uuid(800)
        )
        let approval = try RecoveryHoldResolutionApproval(request: firstRequest, approvingOwner: .accounts)
        let receipt = try await prepared.recovery.resolveHold(approval)
        XCTAssertFalse(receipt.alreadyResolved)
        XCTAssertEqual(receipt.approval, approval)
        XCTAssertEqual(receipt.committedRevision.value, firstView.revision.value + 1)
        let reconciledReceipt = try await prepared.recovery.resolveHold(approval)
        XCTAssertTrue(reconciledReceipt.alreadyResolved, "An exact approval retry reconciles the original receipt.")
        let concurrentReconciliations = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        let retry = try await prepared.recovery.resolveHold(approval)
                        return retry.alreadyResolved
                    } catch {
                        return false
                    }
                }
            }
            var exactRetries = 0
            for await succeeded in group where succeeded { exactRetries += 1 }
            return exactRetries
        }
        XCTAssertEqual(concurrentReconciliations, 2, "Concurrent exact retries must both recover the same durable receipt.")

        let alteredRevision = try StoreRevision(
            schemaID: firstView.revision.schemaID,
            schemaVersion: firstView.revision.schemaVersion,
            scope: firstView.revision.scope,
            generations: firstView.revision.generations,
            value: firstView.revision.value + 1
        )
        let alteredRequest = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: alteredRevision,
            attempt: fixture.uuid(800)
        )
        let alteredApproval = try RecoveryHoldResolutionApproval(request: alteredRequest, approvingOwner: .accounts)
        let conflictingReconciliations = await withTaskGroup(of: String.self, returning: Set<String>.self) { group in
            group.addTask {
                do {
                    let retry = try await prepared.recovery.resolveHold(approval)
                    return retry.alreadyResolved ? "exact-retry" : "unexpected-new-resolution"
                } catch {
                    return "exact-retry-rejected"
                }
            }
            group.addTask {
                do {
                    _ = try await prepared.recovery.resolveHold(alteredApproval)
                    return "altered-approval-accepted"
                } catch {
                    return "altered-approval-rejected"
                }
            }
            var outcomes = Set<String>()
            for await outcome in group { outcomes.insert(outcome) }
            return outcomes
        }
        XCTAssertEqual(
            conflictingReconciliations,
            ["exact-retry", "altered-approval-rejected"],
            "Concurrent reconciliation must return only the original receipt to the exact authority-bound request."
        )
        let revisionAfterConflictingRetry = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(revisionAfterConflictingRetry, receipt.committedRevision,
                       "The rejected conflicting retry must not mutate durable state.")
        try await p15ExpectFailure(.userRejected) {
            try await prepared.recovery.resolveHold(alteredApproval)
        }
        let reusedRequest = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: firstView.revision,
            attempt: fixture.uuid(801)
        )
        let reusedApproval = try RecoveryHoldResolutionApproval(request: reusedRequest, approvingOwner: .accounts)
        try await p15ExpectFailure(.userRejected) {
            try await prepared.recovery.resolveHold(reusedApproval)
        }

        await prepared.recovery.endRecovery(firstView)
        let (secondView, secondQuery, remaining) = try await prepared.journalPage()
        XCTAssertNotEqual(firstQuery, secondQuery)
        guard case .complete = remaining.end else { return XCTFail("Expected complete journal discovery after CAS") }
        let holds = remaining.entries.compactMap { entry -> RecoveryJournalHold? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold
        }
        XCTAssertEqual(holds.count, 1)
        XCTAssertEqual(holds.first?.operation, prepared.operations[1])
        XCTAssertEqual(holds.first?.resource, prepared.resource)
        await prepared.recovery.endRecovery(secondView)
        try await prepared.store.close()
    }

    func testCommittedResolutionCannotBeReconciledAfterOwnerAuthorityReplacement() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 2)
        let (view, _, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(802)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        _ = try await prepared.recovery.resolveHold(approval)
        await prepared.recovery.endRecovery(view)

        try await prepared.recovery.removeOwnerAuthority(fixture.uuid(110))
        let replacement = try RecoveryOwnerAuthorityRegistration(
            id: fixture.uuid(112), instanceID: fixture.uuid(113), owner: .accounts,
            families: [.accountCredentials], scopes: [fixture.accountScope],
            operations: [.holdResolution], registrationRevision: 2, port: prepared.ownerAuthority
        )
        try await prepared.recovery.registerOwnerAuthority(replacement)
        let committedRevision = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)

        try await p15ExpectFailure(.userRejected) {
            try await prepared.recovery.resolveHold(approval)
        }
        let revisionAfterRejectedRetry = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(revisionAfterRejectedRetry, committedRevision,
                       "A mismatched authority must not write during reconciliation.")
        let (currentView, _, remaining) = try await prepared.journalPage()
        let remainingHolds = remaining.entries.compactMap { entry -> RecoveryJournalHold? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold
        }
        XCTAssertEqual(remainingHolds.map(\.operation), [prepared.operations[1]])
        await prepared.recovery.endRecovery(currentView)
        try await prepared.store.close()
    }

    func testHistoricalClassificationRemainsSeparateFromLaterOwnerResolution() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 2)
        let (initialView, _, initialPage) = try await prepared.journalPage()
        guard case .complete = initialPage.end else { return XCTFail("Initial owner inventory must be complete") }
        let firstOperation = try XCTUnwrap(prepared.operations.first)
        let originalRevision = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        await prepared.recovery.endRecovery(initialView)

        let classificationRequest = try HistoricalClassificationRequest(
            subject: .operation(firstOperation.operationID), expectedStoreRevision: originalRevision,
            attemptID: fixture.uuid(930)
        )
        let historical = try await prepared.recovery.classifyHistoricalRecord(classificationRequest)
        guard case .explicitlyMapped = historical.record.disposition else {
            return XCTFail("Before owner resolution, history must record only its existing mapping.")
        }

        let resolutionView = try await prepared.recovery.beginRecovery(fixture.recoveryRequest)
        let resolutionQuery = try RecoveryInventoryQuery(
            view: resolutionView, target: .journal(prepared.resource.key.partition)
        )
        let beforeResolution = try await prepared.recovery.journalInventory(
            RecoveryInventoryRequest(query: resolutionQuery)
        )
        let activeOperations = beforeResolution.entries.compactMap { entry -> OperationIdentity? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold.operation
        }
        XCTAssertEqual(Set(activeOperations), Set(prepared.operations),
                       "Classification alone must leave both current operation holds active.")
        let holdRequest = try fixture.holdRequest(
            resource: prepared.resource, subject: .operation(firstOperation),
            revision: resolutionView.revision, attempt: fixture.uuid(931)
        )
        _ = try await prepared.recovery.resolveHold(
            RecoveryHoldResolutionApproval(request: holdRequest, approvingOwner: .accounts)
        )
        await prepared.recovery.endRecovery(resolutionView)

        let currentClassification = try await prepared.recovery.historicalClassification(
            for: classificationRequest.subject
        )
        XCTAssertEqual(currentClassification, historical.record,
                       "A later owner resolution cannot rewrite the historical classification.")
        let currentView = try await prepared.recovery.beginRecovery(fixture.recoveryRequest)
        let currentQuery = try RecoveryInventoryQuery(
            view: currentView, target: .journal(prepared.resource.key.partition)
        )
        let afterResolution = try await prepared.recovery.journalInventory(
            RecoveryInventoryRequest(query: currentQuery)
        )
        let remainingOperations = afterResolution.entries.compactMap { entry -> OperationIdentity? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold.operation
        }
        XCTAssertEqual(remainingOperations, [prepared.operations[1]],
                       "Only the separately approved individual hold may be resolved.")
        await prepared.recovery.endRecovery(currentView)
        try await prepared.store.close()
    }

    func testHistoricalOwnerReceiptSurvivesAuthorityReplacementButRejectsNewRequestIdentity() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let (view, _, page) = try await prepared.journalPage()
        guard case .complete = page.end else { return XCTFail("Owner inventory must be complete") }
        let operation = try XCTUnwrap(prepared.operations.first)
        let resolutionRequest = try fixture.holdRequest(
            resource: prepared.resource, subject: .operation(operation),
            revision: view.revision, attempt: fixture.uuid(932)
        )
        _ = try await prepared.recovery.resolveHold(
            RecoveryHoldResolutionApproval(request: resolutionRequest, approvingOwner: .accounts)
        )
        await prepared.recovery.endRecovery(view)

        let originalStoreRevision = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        let classificationRequest = try HistoricalClassificationRequest(
            subject: .operation(operation.operationID), expectedStoreRevision: originalStoreRevision,
            attemptID: fixture.uuid(933)
        )
        let originalReceipt = try await prepared.recovery.classifyHistoricalRecord(classificationRequest)
        guard case .ownerVerifiedResolution(let evidence) = originalReceipt.record.disposition else {
            return XCTFail("The original registered resolution must be captured as historical evidence.")
        }
        XCTAssertEqual(evidence.first?.authorityInstanceID, fixture.uuid(111))
        XCTAssertEqual(originalReceipt.record.authorityRegistrationRevision, 1)

        try await prepared.recovery.removeOwnerAuthority(fixture.uuid(110))
        try await prepared.recovery.registerOwnerAuthority(
            RecoveryOwnerAuthorityRegistration(
                id: fixture.uuid(112), instanceID: fixture.uuid(113), owner: .accounts,
                families: [.accountCredentials], scopes: [fixture.accountScope],
                operations: [.holdResolution], registrationRevision: 2, port: prepared.ownerAuthority
            )
        )
        let exactRetry = try await prepared.recovery.classifyHistoricalRecord(classificationRequest)
        XCTAssertTrue(exactRetry.alreadyCommitted)
        XCTAssertEqual(exactRetry.record, originalReceipt.record,
                       "Authority replacement changes current authority, not the durable historical receipt.")

        let changedRequest = try HistoricalClassificationRequest(
            subject: classificationRequest.subject,
            expectedStoreRevision: try originalStoreRevision.successor(),
            attemptID: classificationRequest.attemptID
        )
        let revisionBeforeRejectedRetry = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        do {
            _ = try await prepared.recovery.classifyHistoricalRecord(changedRequest)
            XCTFail("A new request under the replaced authority cannot inherit the old classification receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let revisionAfterRejectedRetry = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(revisionAfterRejectedRetry, revisionBeforeRejectedRetry,
                       "A conflicting retry must not mutate persisted history or current obligations.")

        try await prepared.store.close()
        let reopened = fixture.makeStore()
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("Store must reopen") }
        let reopenedRecovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let afterRestart = try await reopenedRecovery.classifyHistoricalRecord(classificationRequest)
        XCTAssertTrue(afterRestart.alreadyCommitted)
        XCTAssertEqual(afterRestart.record, originalReceipt.record)
        try await reopened.close()
    }

    func testAuthorizationDigestBindsAuthorityAndAttestationRevisions() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let (view, _, _) = try await prepared.journalPage()
        let originalRequest = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(804)
        )
        let baseRegistrationID = fixture.uuid(850)
        let baseInstanceID = fixture.uuid(851)
        let baseAttestationID = fixture.uuid(852)
        let baseInventoryDigest = String(repeating: "a", count: 64)
        func digest(
            request: RecoveryHoldResolutionRequest? = nil,
            registrationID: UUID? = nil,
            instanceID: UUID? = nil,
            registrationRevision: UInt64? = nil,
            attestationID: UUID? = nil,
            inventoryRevision: UInt64? = nil,
            inventoryDigest: String? = nil
        ) throws -> String {
            try JournalStoredHoldResolution.authorizationDigest(
                request: request ?? originalRequest,
                registrationID: registrationID ?? baseRegistrationID,
                instanceID: instanceID ?? baseInstanceID,
                registrationRevision: registrationRevision ?? 1,
                inventoryAttestationID: attestationID ?? baseAttestationID,
                inventoryRevision: inventoryRevision ?? 4,
                inventoryDigest: inventoryDigest ?? baseInventoryDigest
            )
        }
        let original = try digest()
        XCTAssertNotEqual(try digest(registrationID: fixture.uuid(853)), original)
        XCTAssertNotEqual(try digest(instanceID: fixture.uuid(854)), original)
        XCTAssertNotEqual(try digest(registrationRevision: 2), original)
        XCTAssertNotEqual(try digest(attestationID: fixture.uuid(855)), original)
        XCTAssertNotEqual(try digest(inventoryRevision: 5), original)
        XCTAssertNotEqual(try digest(inventoryDigest: String(repeating: "b", count: 64)), original)
        let alteredApprovalRevision = try StoreRevision(
            schemaID: view.revision.schemaID,
            schemaVersion: view.revision.schemaVersion,
            scope: view.revision.scope,
            generations: view.revision.generations,
            value: view.revision.value + 1
        )
        let alteredRequest = try fixture.holdRequest(
            resource: prepared.resource, subject: .operation(prepared.operations[0]),
            revision: alteredApprovalRevision, attempt: fixture.uuid(804)
        )
        XCTAssertNotEqual(try digest(request: alteredRequest), original)
        await prepared.recovery.endRecovery(view)
        try await prepared.store.close()
    }

    func testCancellationDuringOwnerInventoryDoesNotRequestApprovalOrResolveHold() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let (view, query, initialPage) = try await prepared.journalPage()
        XCTAssertEqual(initialPage.entries.count, 1)
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(805)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)

        await prepared.ownerAuthority.pauseNextInventory()
        let resolution = Task { try await prepared.recovery.resolveHold(approval) }
        await prepared.ownerAuthority.waitUntilInventoryIsPaused()
        resolution.cancel()
        await prepared.ownerAuthority.resumeInventory()

        do {
            _ = try await resolution.value
            XCTFail("Cancellation during owner inventory must prevent the approval and commit.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let authorizationCount = await prepared.ownerAuthority.authorizationCount()
        XCTAssertEqual(authorizationCount, 0, "Owner approval must not be requested after cancellation.")

        let unchanged = try await prepared.recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(unchanged.entries.count, 1, "The cancelled attempt must leave its hold unchanged.")
        await prepared.recovery.endRecovery(view)
        try await prepared.store.close()
    }

    func testConcurrentApprovalAttemptsHaveSingleDurableWinner() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 2)
        let (view, _, initialPage) = try await prepared.journalPage()
        XCTAssertEqual(initialPage.entries.count, 2)
        let subject = RecoveryHoldSubject.operation(prepared.operations[0])
        let firstRequest = try fixture.holdRequest(
            resource: prepared.resource, subject: subject, revision: view.revision, attempt: fixture.uuid(806)
        )
        let secondRequest = try fixture.holdRequest(
            resource: prepared.resource, subject: subject, revision: view.revision, attempt: fixture.uuid(807)
        )
        let approvals = try [firstRequest, secondRequest].map {
            try RecoveryHoldResolutionApproval(request: $0, approvingOwner: .accounts)
        }

        let successfulAttempts = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for approval in approvals {
                group.addTask {
                    do {
                        _ = try await prepared.recovery.resolveHold(approval)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var successes = 0
            for await succeeded in group where succeeded { successes += 1 }
            return successes
        }
        XCTAssertEqual(successfulAttempts, 1, "Only one attempt may consume the exact persisted hold.")
        let authorizationCount = await prepared.ownerAuthority.authorizationCount()
        XCTAssertEqual(authorizationCount, 1, "The losing attempt must not obtain a second owner approval.")
        await prepared.recovery.endRecovery(view)

        let (restoredView, _, remaining) = try await prepared.journalPage()
        let remainingHolds = remaining.entries.compactMap { entry -> RecoveryJournalHold? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold
        }
        XCTAssertEqual(remainingHolds.count, 1)
        XCTAssertEqual(remainingHolds.first?.operation, prepared.operations[1])
        await prepared.recovery.endRecovery(restoredView)
        try await prepared.store.close()
    }

    func testActiveVaultLeaseBlocksHoldResolutionWithoutReadingSecretPayload() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let ownerOperation = fixture.identity(1)
        let vaultScope = try VaultScope(
            owner: .accounts,
            operation: ownerOperation,
            scope: fixture.accountScope,
            generations: fixture.generations,
            allowedActions: [.borrow, .release],
            allowedPurposes: [.accountCredential],
            deadline: fixture.deadline
        )
        let borrowReceipt = try await prepared.vault.vault(
            .borrow(prepared.secret, operation: ownerOperation, leaseDeadline: fixture.deadline),
            authorization: vaultScope
        )
        guard case .borrowed(let lease) = borrowReceipt.outcome else {
            return XCTFail("Expected a scoped active Vault lease for the fixture resource.")
        }
        let (view, query, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(808)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        try await p15ExpectFailure(.userRejected) { try await prepared.recovery.resolveHold(approval) }
        XCTAssertEqual(prepared.keychain.secretReadCalls, 0, "Recovery validation must use Keychain metadata only.")

        let releaseReceipt = try await prepared.vault.vault(.release(lease), authorization: vaultScope)
        guard case .released = releaseReceipt.outcome else { return XCTFail("Expected the fixture lease to release") }
        let unchanged = try await prepared.recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(unchanged.entries.count, 1, "An active lease blocks hold resolution without changing the hold.")
        await prepared.recovery.endRecovery(view)
        try await prepared.store.close()
    }

    func testMissingOrUnregisteredOwnerAuthorityFailsClosed() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1, registerOwner: false)
        let (view, _, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(810)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        try await p15ExpectFailure(.unavailable) { try await prepared.recovery.resolveHold(approval) }
        await prepared.recovery.endRecovery(view)
        try await prepared.store.close()
    }

    func testEventConsumerApprovalResolvesOnlyItsOwnOutboxHold() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 0)
        let (plan, initial) = try fixture.operationPlan(10)
        let operation = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let journal = OperationJournalStore(store: prepared.store, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let holds = try [CommittedEventConsumerID.notifications, .widgetProjection].map { consumer in
            try RecoveryOutboxHold(
                resource: prepared.resource,
                owner: .appManagement,
                operation: operation,
                scope: fixture.installationScope,
                generations: ContextGenerations(),
                eventRevision: EventSequence(rawValue: committed.revision.rawValue),
                consumer: consumer,
                delivery: .awaitingAcknowledgement
            )
        }
        _ = try await journal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds(holds))
        )

        let (view, _, page) = try await prepared.journalPage()
        XCTAssertEqual(page.entries.count, 0, "The operation itself must not create an extra hold.")
        let outboxQuery = try RecoveryInventoryQuery(view: view, target: .outbox(prepared.resource.key.partition))
        let outboxPage = try await prepared.recovery.outboxEntries(RecoveryInventoryRequest(query: outboxQuery))
        guard case .complete = outboxPage.end else { return XCTFail("Expected complete outbox hold discovery.") }
        XCTAssertEqual(outboxPage.entries.count, 2)

        let notification = try XCTUnwrap(outboxPage.entries.compactMap { entry -> RecoveryOutboxHold? in
            guard case .hold(let hold) = entry, hold.consumer == .notifications else { return nil }
            return hold
        }.first)
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .event(operation: operation, revision: notification.eventRevision, consumer: notification.consumer),
            revision: view.revision,
            attempt: fixture.uuid(850)
        )
        let receipt = try await prepared.recovery.resolveHold(
            RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        )
        XCTAssertFalse(receipt.alreadyResolved)
        await prepared.recovery.endRecovery(view)

        let (remainingView, _, _) = try await prepared.journalPage()
        let remainingQuery = try RecoveryInventoryQuery(
            view: remainingView, target: .outbox(prepared.resource.key.partition)
        )
        let remaining = try await prepared.recovery.outboxEntries(RecoveryInventoryRequest(query: remainingQuery))
        guard case .complete = remaining.end else { return XCTFail("Expected complete remaining outbox evidence.") }
        XCTAssertEqual(remaining.entries.count, 1)
        guard case .hold(let preserved) = try XCTUnwrap(remaining.entries.first) else {
            return XCTFail("The unrelated consumer obligation must remain a hold.")
        }
        XCTAssertEqual(preserved.consumer, .widgetProjection)
        XCTAssertEqual(preserved.resource, prepared.resource)
        await prepared.recovery.endRecovery(remainingView)
        try await prepared.store.close()
    }

    func testIncompleteOwnerPagesAndMismatchedApprovalCannotResolveHold() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let incomplete = try await fixture.prepare(operationCount: 1, ownerInventory: .incomplete)
        let (incompleteView, _, _) = try await incomplete.journalPage()
        let incompleteRequest = try fixture.holdRequest(
            resource: incomplete.resource,
            subject: .operation(incomplete.operations[0]),
            revision: incompleteView.revision,
            attempt: fixture.uuid(820)
        )
        let incompleteApproval = try RecoveryHoldResolutionApproval(
            request: incompleteRequest,
            approvingOwner: .accounts
        )
        try await p15ExpectFailure(.unavailable) {
            try await incomplete.recovery.resolveHold(incompleteApproval)
        }
        await incomplete.recovery.endRecovery(incompleteView)
        try await incomplete.store.close()

        let forgedFixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: forgedFixture.rootURL) }
        let forged = try await forgedFixture.prepare(operationCount: 1, ownerInventory: .complete, forgeApproval: true)
        let (forgedView, _, _) = try await forged.journalPage()
        let forgedRequest = try forgedFixture.holdRequest(
            resource: forged.resource,
            subject: .operation(forged.operations[0]),
            revision: forgedView.revision,
            attempt: forgedFixture.uuid(821)
        )
        let forgedApproval = try RecoveryHoldResolutionApproval(request: forgedRequest, approvingOwner: .accounts)
        try await p15ExpectFailure(.userRejected) { try await forged.recovery.resolveHold(forgedApproval) }
        let (unchangedView, _, unchanged) = try await forged.journalPage()
        XCTAssertEqual(unchanged.entries.count, 1)
        await forged.recovery.endRecovery(unchangedView)
        await forged.recovery.endRecovery(forgedView)
        try await forged.store.close()
    }

    func testTransactionFailureRollsBackAndUnknownCommitIsReconciledAfterRestart() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let (view, _, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(830)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)

        await prepared.store.armFaultForTesting(.failAfterFirstMutation)
        try await p15ExpectFailure(.persistenceFailure) { try await prepared.recovery.resolveHold(approval) }
        let (rollbackView, _, afterRollback) = try await prepared.journalPage()
        XCTAssertEqual(afterRollback.entries.count, 1, "Failed transaction must preserve the original hold.")
        await prepared.recovery.endRecovery(rollbackView)
        await prepared.recovery.endRecovery(view)

        let retryView = try await prepared.recovery.beginRecovery(fixture.recoveryRequest)
        let retryRequest = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: retryView.revision,
            attempt: fixture.uuid(831)
        )
        let unknownApproval = try RecoveryHoldResolutionApproval(request: retryRequest, approvingOwner: .accounts)
        await prepared.store.armFaultForTesting(.unknownAfterSave)
        try await p15ExpectFailure(.unknownOutcome) {
            try await prepared.recovery.resolveHold(unknownApproval)
        }
        await prepared.recovery.endRecovery(retryView)
        try await prepared.store.close()

        let restartedStore = fixture.makeStore()
        guard case .ready = try await restartedStore.open(fixture.schema) else {
            return XCTFail("Persisted recovery state must reopen")
        }
        let restartedRecovery = try ResourceRecoveryStore(
            store: restartedStore,
            schema: fixture.schema,
            clock: fixture.clock,
            vault: prepared.vault
        )
        try await restartedRecovery.registerOwnerAuthority(
            RecoveryOwnerAuthorityRegistration(
                id: fixture.uuid(110), instanceID: fixture.uuid(111), owner: .accounts,
                families: [.accountCredentials], scopes: [fixture.accountScope],
                operations: [.holdResolution], registrationRevision: 1, port: prepared.ownerAuthority
            )
        )
        let reconciled = try await restartedRecovery.resolveHold(unknownApproval)
        XCTAssertTrue(reconciled.alreadyResolved)
        XCTAssertEqual(reconciled.approval, unknownApproval)
        let restoredView = try await restartedRecovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: restoredView, target: .journal(prepared.resource.key.partition))
        let page = try await restartedRecovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .complete = page.end else { return XCTFail("Expected complete restored journal evidence") }
        XCTAssertTrue(page.entries.isEmpty, "The committed resolution must survive restart.")
        await restartedRecovery.endRecovery(restoredView)
        try await restartedStore.close()
    }

    func testOwnerInventoryCannotMixPagesFromDifferentOwnerRevisions() async throws {
        let fixture = try P15Fixture(deterministicIdentity: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1, ownerInventory: .changingPaged)
        let firstReference = await prepared.ownerAuthority.referenceForTesting()
        let firstFingerprint = try p15OwnerReferenceFingerprint(firstReference)
        let replacementReference = try RecoveryOwnerReference(
            resource: firstReference.resource,
            holder: firstReference.holder,
            source: .staged(fixture.identity(1)),
            committedRevision: firstReference.committedRevision
        )
        let replacementFingerprint = try p15OwnerReferenceFingerprint(replacementReference)
        XCTAssertGreaterThan(replacementFingerprint, firstFingerprint,
                             "The fixed fixture must exercise a valid next-page fingerprint ordering.")
        XCTAssertNotEqual(firstReference, replacementReference)
        XCTAssertEqual([firstReference].count, [replacementReference].count)
        await prepared.ownerAuthority.replaceSecondPage(with: replacementReference)

        let (view, query, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(803)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        try await p15ExpectFailure(.staleGeneration) {
            try await prepared.recovery.resolveHold(approval)
        }
        let authorizationCount = await prepared.ownerAuthority.authorizationCount()
        XCTAssertEqual(authorizationCount, 0)
        let unchanged = try await prepared.recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(unchanged.entries.count, 1, "Mixed-snapshot evidence must leave the original hold unchanged.")
        await prepared.recovery.endRecovery(view)
        try await prepared.store.close()
    }

    func testExpiredRecoveryViewIsRejectedAndActiveHoldPreventsReservation() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 1)
        let (view, _, _) = try await prepared.journalPage()
        let request = try fixture.holdRequest(
            resource: prepared.resource,
            subject: .operation(prepared.operations[0]),
            revision: view.revision,
            attempt: fixture.uuid(840)
        )
        let approval = try RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        fixture.clock.set(MonotonicInstant(uptimeNanoseconds: 200_000))
        try await p15ExpectFailure(.deadlineExceeded) { try await prepared.recovery.resolveHold(approval) }
        await prepared.recovery.endRecovery(view)
        fixture.clock.set(MonotonicInstant(uptimeNanoseconds: 100))
        let (reservationView, _, _) = try await prepared.journalPage()
        let identity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(prepared.resource))
        try await p15ExpectFailure(.userRejected) {
            try await prepared.recovery.reserveRecoveryResource(
                identity,
                id: fixture.uuid(841),
                operation: prepared.operations[0],
                in: reservationView
            )
        }
        let query = try RecoveryInventoryQuery(view: reservationView, target: .journal(prepared.resource.key.partition))
        let afterRejectedReservation = try await prepared.recovery.journalInventory(
            RecoveryInventoryRequest(query: query)
        )
        XCTAssertEqual(afterRejectedReservation.entries.count, 1, "A rejected reservation leaves the active hold intact.")
        await prepared.recovery.endRecovery(reservationView)
        try await prepared.store.close()
    }

    func testReservationPersistsCurrentRecoverySessionAndRejectsStaleReuse() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.prepare(operationCount: 0)
        let (view, _, _) = try await prepared.journalPage()
        let identity = try RecoveryPhysicalResourceIdentity(
            family: .accountCredentials,
            storage: .vault,
            namespaceDigest: String(repeating: "a", count: 64),
            scope: fixture.accountScope,
            generations: fixture.generations,
            resourceID: fixture.uuid(845)
        )
        let operation = OperationIdentity(
            operationID: OperationID(fixture.uuid(847)),
            attemptID: AttemptID(fixture.uuid(848))
        )
        let reservedRevision = try await prepared.recovery.reserveRecoveryResource(
            identity,
            id: fixture.uuid(846),
            operation: operation,
            in: view
        )
        XCTAssertEqual(reservedRevision.value, view.revision.value + 1)

        try await p15ExpectFailure(.staleGeneration) {
            try await prepared.recovery.reserveRecoveryResource(
                identity,
                id: fixture.uuid(849),
                operation: operation,
                in: view
            )
        }
        let currentRevision = try await prepared.store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(currentRevision, reservedRevision, "Rejecting a stale session must not write another reservation.")
        try await prepared.store.close()
    }
}

private func p15UUID(_ suffix: Int) -> UUID {
    var bytes = [UInt8](repeating: 0, count: 16)
    bytes[12] = UInt8((suffix >> 24) & 0xff)
    bytes[13] = UInt8((suffix >> 16) & 0xff)
    bytes[14] = UInt8((suffix >> 8) & 0xff)
    bytes[15] = UInt8(suffix & 0xff)
    return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
}

struct P15Fixture: Sendable {

    let rootURL: URL
    let installationID: InstallationID
    let accountID: AccountID
    let accountScope: Scope
    let installationScope: Scope
    let generations: ContextGenerations
    let schema: StoreSchema
    fileprivate let clock: P15Clock
    let deadline: MonotonicDeadline
    let recoveryRequest: ResourceRecoveryRequest

    init(deterministicIdentity: Bool = false) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPST0015-\(UUID().uuidString)")
        installationID = InstallationID(rawValue: deterministicIdentity ? p15UUID(50_001) : UUID())
        accountID = AccountID(deterministicIdentity ? p15UUID(50_002) : UUID())
        accountScope = try Scope(installationID: installationID, accountID: accountID)
        installationScope = try Scope(installationID: installationID)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: deterministicIdentity ? p15UUID(50_003) : UUID()),
            version: 2, minimumReadableVersion: 1
        )
        clock = P15Clock()
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        recoveryRequest = ResourceRecoveryRequest(installationID: installationID, deadline: deadline)
    }

    func uuid(_ suffix: Int) -> UUID {
        p15UUID(suffix)
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
    }

    func identity(_ number: UInt8) -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: uuid(Int(number))),
            attemptID: AttemptID(rawValue: uuid(Int(number) + 20)),
            requestID: RequestID(rawValue: uuid(Int(number) + 40))
        )
    }

    func operationPlan(_ number: UInt8) throws -> (OperationPlan, OperationSnapshot) {
        let identity = identity(number)
        let context = try FrozenContext(
            operationID: identity.operationID,
            scope: installationScope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground
        )
        let digest = try SHA256Digest(bytes: Data(repeating: number, count: 32))
        let version = OperationPlanVersion(revision: 1, digest: digest)
        let plan = try OperationPlan(kind: .install, context: context, requestID: identity.requestID!,
                                     version: version, deadline: deadline)
        return (plan, try OperationSnapshot(plan: plan, attemptID: identity.attemptID))
    }

    func queueEvent(_ initial: OperationSnapshot) throws -> (OperationEvent, OperationSnapshot) {
        let admission = OperationPlanAdmissionEvidence(
            requestID: initial.plan.requestID,
            version: initial.plan.version,
            disposition: .accepted,
            at: clock.now()
        )
        let event = OperationEvent(
            operationID: initial.operationID,
            attemptID: initial.attemptID,
            expectedRevision: initial.revision,
            payload: .transition(to: .queued, evidence: .planAdmitted(admission))
        )
        return (event, try OperationReducer().reduce(initial, event))
    }

    func holdRequest(
        resource: RecoveryResource,
        subject: RecoveryHoldSubject,
        revision: StoreRevision,
        attempt: UUID
    ) throws -> RecoveryHoldResolutionRequest {
        try RecoveryHoldResolutionRequest(owner: .accounts, resource: resource, subject: subject,
                                          expectedStoreRevision: revision, resolutionAttemptID: attempt)
    }

    func accountRecord(_ reference: SecretRef) throws -> AccountRecord {
        let account = AccountReference(accountID: accountID, revision: AccountRecordRevision(rawValue: 1),
                                       generation: try XCTUnwrap(generations.account))
        let claim = try AppleAccountIdentityClaim(realmID: AppleRealmID(rawValue: "synthetic"), dsid: AppleDSID(rawValue: "42"))
        return try AccountRecord(reference: account, installationID: installationID,
                                 emailLocator: AccountEmailLocator(rawValue: "p15@example.invalid"),
                                 displayName: nil, verifiedIdentity: VerifiedAppleAccountIdentity(claim: claim),
                                 status: .verified, selectedMembership: nil, credentialReference: reference)
    }

    fileprivate func prepare(
        operationCount: Int,
        registerOwner: Bool = true,
        ownerInventory: P15OwnerInventoryMode = .complete,
        forgeApproval: Bool = false,
        ownerRevisionOffset: UInt64 = 0
    ) async throws -> P15Prepared {
        let store = makeStore()
        guard case .ready = try await store.open(schema) else { throw P15TestError.storeUnavailable }
        let keychain = P15Keychain()
        let vault = try ScopedVault(keychain: keychain, clock: clock, inputAccess: P15InputAccess())
        let ownerIdentity = identity(1)
        let vaultScope = try VaultScope(owner: .accounts, operation: ownerIdentity, scope: accountScope,
                                        generations: generations, allowedActions: [.store],
                                        allowedPurposes: [.accountCredential], deadline: deadline)
        let input = SecretInput(id: uuid(101), issuer: .appPresentation, intendedConsumer: .accounts,
                                purpose: .accountCredential, operation: ownerIdentity, scope: accountScope,
                                generations: generations, deadline: deadline)
        let vaultReceipt = try await vault.vault(.store(input, protectionClass: .accountCredential), authorization: vaultScope)
        guard case .stored(let secret) = vaultReceipt.outcome else { throw P15TestError.secretNotStored }
        let partition = try RecoveryPartition(family: .accountCredentials, scope: accountScope, storage: .vault)
        let metadata = try await vault.recoveryMetadataInventoryPage(
            partition: partition, registeredBindings: [], afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )
        guard let resource = metadata.entries.first(where: { $0.resource.key.id == secret.id })?.resource else {
            throw P15TestError.secretNotStored
        }

        let initialOwnerRevision = try await store.revision(for: accountScope, generations: generations)
        let accountRecord = try accountRecord(secret)
        let ownerPlan = try OwnerMutationPlan(id: ownerIdentity.operationID.rawValue, owner: .accounts,
                                              operation: ownerIdentity, scope: accountScope,
                                              generations: generations, deadline: deadline,
                                              mutations: [.upsert(.account(accountRecord))])
        _ = try await store.commit(.ownerChanges(ownerPlan), expectedRevision: initialOwnerRevision)
        let ownerRevision = try await store.revision(for: accountScope, generations: generations)
        let (ownerRevisionValue, ownerRevisionOverflow) = ownerRevision.value.addingReportingOverflow(ownerRevisionOffset)
        guard !ownerRevisionOverflow else { throw P15TestError.storeUnavailable }
        let attestedOwnerRevision = try StoreRevision(
            schemaID: ownerRevision.schemaID,
            schemaVersion: ownerRevision.schemaVersion,
            scope: ownerRevision.scope,
            generations: ownerRevision.generations,
            value: ownerRevisionValue
        )
        let ownerReference = try RecoveryOwnerReference(resource: resource, holder: .accounts,
                                                        source: .committed(.account(accountID)),
                                                        committedRevision: attestedOwnerRevision)
        let ownerAuthority = P15OwnerAuthority(reference: ownerReference, mode: ownerInventory,
                                               forgeApproval: forgeApproval, fixture: self)
        let recovery = try ResourceRecoveryStore(store: store, schema: schema, clock: clock, vault: vault)
        if registerOwner {
            let registration = try RecoveryOwnerAuthorityRegistration(
                id: uuid(110), instanceID: uuid(111), owner: .accounts,
                families: [.accountCredentials], scopes: [accountScope],
                operations: [.holdResolution], registrationRevision: 1, port: ownerAuthority
            )
            try await recovery.registerOwnerAuthority(registration)
        }

        let journal = OperationJournalStore(store: store, schema: schema)
        var operationIDs: [OperationIdentity] = []
        for offset in 0..<operationCount {
            let number = UInt8(10 + offset)
            let (plan, initial) = try operationPlan(number)
            // Recovery hold subjects use the canonical operation/attempt identity exposed by
            // journal discovery. RequestID is stored separately by the journal and is not part
            // of the recovery-row key or the persisted hold subject.
            operationIDs.append(OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID))
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
            )
        }
        return P15Prepared(store: store, vault: vault, recovery: recovery, ownerAuthority: ownerAuthority, resource: resource,
                           keychain: keychain, secret: secret, operations: operationIDs, fixture: self)
    }

    func historicalClassificationFixture() async throws -> (
        store: PrivateStore,
        recovery: ResourceRecoveryStore,
        schema: StoreSchema,
        subject: HistoricalRecordSubject,
        revision: StoreRevision
    ) {
        let prepared = try await prepare(operationCount: 1)
        let (view, _, page) = try await prepared.journalPage()
        guard case .complete = page.end else { throw P15TestError.storeUnavailable }
        let operation = try XCTUnwrap(prepared.operations.first)
        let request = try holdRequest(
            resource: prepared.resource,
            subject: .operation(operation),
            revision: view.revision,
            attempt: uuid(901)
        )
        _ = try await prepared.recovery.resolveHold(
            RecoveryHoldResolutionApproval(request: request, approvingOwner: .accounts)
        )
        await prepared.recovery.endRecovery(view)
        let revision = try await prepared.store.recoveryStoreRevision(schema: schema)
        return (prepared.store, prepared.recovery, schema, .operation(operation.operationID), revision)
    }
}

private struct P15Prepared: Sendable {
    let store: PrivateStore
    let vault: ScopedVault
    let recovery: ResourceRecoveryStore
    let ownerAuthority: P15OwnerAuthority
    let resource: RecoveryResource
    let keychain: P15Keychain
    let secret: SecretRef
    let operations: [OperationIdentity]
    let fixture: P15Fixture

    func journalPage() async throws -> (ResourceRecoveryView, RecoveryInventoryQuery, RecoveryInventoryPage<RecoveryJournalEntry>) {
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        return (view, query, page)
    }
}

private enum P15OwnerInventoryMode: Equatable, Sendable { case complete, paged, changingPaged, incomplete }

private actor P15OwnerAuthority: ResourceOwnerRecoveryPort {
    nonisolated let owner: ProtectedValueOwner = .accounts
    private let reference: RecoveryOwnerReference
    private let mode: P15OwnerInventoryMode
    private let forgeApproval: Bool
    private let fixture: P15Fixture
    private var pauseNextInventoryRequest = false
    private var inventoryPauseStarted = false
    private var inventoryStartedContinuation: CheckedContinuation<Void, Never>?
    private var inventoryResumeContinuation: CheckedContinuation<Void, Never>?
    private var holdAuthorizationCount = 0
    private var secondPageReplacement: RecoveryOwnerReference?

    init(reference: RecoveryOwnerReference, mode: P15OwnerInventoryMode, forgeApproval: Bool, fixture: P15Fixture) {
        self.reference = reference
        self.mode = mode
        self.forgeApproval = forgeApproval
        self.fixture = fixture
    }

    func pauseNextInventory() {
        pauseNextInventoryRequest = true
    }

    func waitUntilInventoryIsPaused() async {
        if inventoryPauseStarted { return }
        await withCheckedContinuation { continuation in
            inventoryStartedContinuation = continuation
        }
    }

    func resumeInventory() {
        let continuation = inventoryResumeContinuation
        inventoryResumeContinuation = nil
        continuation?.resume()
    }

    func authorizationCount() -> Int { holdAuthorizationCount }

    func referenceForTesting() -> RecoveryOwnerReference { reference }

    func replaceSecondPage(with reference: RecoveryOwnerReference) {
        secondPageReplacement = reference
    }

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target,
              partition == reference.resource.key.partition else {
            throw P15TestError.wrongInventoryQuery
        }
        if pauseNextInventoryRequest {
            pauseNextInventoryRequest = false
            await withCheckedContinuation { continuation in
                inventoryPauseStarted = true
                inventoryStartedContinuation?.resume()
                inventoryStartedContinuation = nil
                inventoryResumeContinuation = continuation
            }
            inventoryPauseStarted = false
        }
        if mode == .incomplete {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.partial))
        }
        if mode == .changingPaged, request.after == nil {
            let cursor = try RecoveryInventoryCursor(
                id: fixture.uuid(123), query: request.query, scannedCount: 1,
                inventoryRevision: reference.committedRevision.value
            )
            return try RecoveryInventoryPage(request: request, entries: [reference], end: .next(cursor))
        }
        if mode == .changingPaged {
            guard request.after?.scannedCount == 1, let secondPageReplacement else {
                throw P15TestError.wrongInventoryQuery
            }
            let attestation = RecoveryInventoryAttestation(
                id: fixture.uuid(124), query: request.query,
                inventoryRevision: reference.committedRevision.value + 1, scannedCount: 2
            )
            return try RecoveryInventoryPage(request: request, entries: [secondPageReplacement], end: .complete(attestation))
        }
        if mode == .paged, request.after == nil {
            let cursor = try RecoveryInventoryCursor(
                id: fixture.uuid(123), query: request.query, scannedCount: 1,
                inventoryRevision: reference.committedRevision.value
            )
            return try RecoveryInventoryPage(request: request, entries: [reference], end: .next(cursor))
        }
        if mode == .paged {
            guard request.after?.scannedCount == 1 else { throw P15TestError.wrongInventoryQuery }
            let attestation = RecoveryInventoryAttestation(id: fixture.uuid(124), query: request.query,
                                                           inventoryRevision: reference.committedRevision.value,
                                                           scannedCount: 1)
            return try RecoveryInventoryPage(request: request, entries: [], end: .complete(attestation))
        }
        let attestation = RecoveryInventoryAttestation(id: fixture.uuid(120), query: request.query,
                                                       inventoryRevision: reference.committedRevision.value,
                                                       scannedCount: 1)
        return try RecoveryInventoryPage(request: request, entries: [reference], end: .complete(attestation))
    }

    func authorizeCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupAuthorizationResult { throw P15TestError.unexpectedCleanup }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw P15TestError.unexpectedCleanup
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        holdAuthorizationCount += 1
        let approvedRequest: RecoveryHoldResolutionRequest
        if forgeApproval {
            approvedRequest = try RecoveryHoldResolutionRequest(
                owner: request.owner, resource: request.resource, subject: request.subject,
                expectedStoreRevision: request.expectedStoreRevision,
                resolutionAttemptID: fixture.uuid(122)
            )
        } else {
            approvedRequest = request
        }
        return try RecoveryHoldResolutionApproval(request: approvedRequest, approvingOwner: owner)
    }
}

private struct P15OwnerReferenceRevisionFingerprint: Codable, Sendable {
    let schemaID: UUID
    let schemaVersion: UInt32
    let scope: Scope
    let generations: ContextGenerations
    let value: UInt64
}

private struct P15OwnerReferenceFingerprint: Codable, Sendable {
    let resource: JournalRecoveryResourceArchive
    let holder: String
    let sourceKind: String
    let sourceIdentity: String
    let revision: P15OwnerReferenceRevisionFingerprint
}

private func p15OwnerReferenceFingerprint(_ entry: RecoveryOwnerReference) throws -> String {
    let sourceKind: String
    let sourceIdentity: String
    switch entry.source {
    case .committed(let key):
        sourceKind = "committed"
        sourceIdentity = try PrivatePersistenceKey.record(key)
    case .retained(let key):
        sourceKind = "retained"
        sourceIdentity = try PrivatePersistenceKey.record(key)
    case .staged(let operation):
        sourceKind = "staged"
        sourceIdentity = p15Digest(try RecoveryRecordCodec.canonicalEncode(operation))
    case .pendingRecovery(let operation):
        sourceKind = "pendingRecovery"
        sourceIdentity = p15Digest(try RecoveryRecordCodec.canonicalEncode(operation))
    }
    let material = P15OwnerReferenceFingerprint(
        resource: JournalRecoveryResourceArchive(entry.resource),
        holder: entry.holder.rawValue,
        sourceKind: sourceKind,
        sourceIdentity: sourceIdentity,
        revision: P15OwnerReferenceRevisionFingerprint(
            schemaID: entry.committedRevision.schemaID.rawValue,
            schemaVersion: entry.committedRevision.schemaVersion,
            scope: entry.committedRevision.scope,
            generations: entry.committedRevision.generations,
            value: entry.committedRevision.value
        )
    )
    return p15Digest(try RecoveryRecordCodec.canonicalEncode(material))
}

private func p15Digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private final class P15Clock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 100)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: MonotonicInstant) { lock.withLock { instant = value } }
}

private struct P15InputAccess: VaultSecretInputAccess {
    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        try Data([0x5A, 0x11]).withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: input.issuer))
        }
    }
}

private final class P15Keychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.pst0015")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainInventoryItem] = [:]
    private var revision: UInt64 = 1
    private var secretReadCount = 0

    var secretReadCalls: Int { lock.withLock { secretReadCount } }

    var protectionEpoch: UInt64 { 1 }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier,
                account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false,
                accessGroup: nil
            )
            records[account] = ScopedVaultKeychainInventoryItem(metadata: metadata, attributes: attributes)
            revision += 1
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if includeSecret { secretReadCount += 1 }
            guard let record = records[account] else { return .failure(errSecItemNotFound) }
            let attributes = record.attributes
            return .success(ScopedVaultKeychainRecord(metadata: record.metadata,
                                                       secret: includeSecret ? Data([0x5A, 0x11]) : nil,
                                                       attributes: attributes))
        }
    }

    func delete(account: String) -> OSStatus { errSecItemNotFound }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            guard (1...128).contains(limit) else { return .failure(errSecParam) }
            let all = records.values.sorted { $0.attributes.account < $1.attributes.account }
            let remaining = all.filter { item in afterAccount.map { item.attributes.account > $0 } ?? true }
            let items = Array(remaining.prefix(limit))
            let next = remaining.count > items.count ? items.last?.attributes.account : nil
            return .page(items: items, revision: revision, nextAccount: next)
        }
    }
}

private enum P15TestError: Error {
    case storeUnavailable
    case secretNotStored
    case wrongInventoryQuery
    case unexpectedCleanup
}

private func p15ExpectFailure<Result>(
    _ code: FailureCode,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ work: () async throws -> Result
) async throws {
    do {
        _ = try await work()
        XCTFail("Expected \(code)", file: file, line: line)
    } catch let failure as Failure {
        XCTAssertEqual(failure.code, code, file: file, line: line)
    }
}
