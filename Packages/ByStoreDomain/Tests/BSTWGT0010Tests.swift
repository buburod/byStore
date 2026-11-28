import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTWGT0010Tests: XCTestCase {
    func testPublicContractIsSendableRedactedNonCodableAndExternallyConformable() async throws {
        wgtRequireSendable((any WidgetBridgePort).self)
        wgtRequireSendable(WidgetProjectionContext.self)
        wgtRequireSendable(WidgetProjection.self)
        wgtRequireSendable(WidgetApplicationSnapshot.self)
        wgtRequireSendable(WidgetOperationSummary.self)
        wgtRequireSendable(WidgetQuery.self)
        wgtRequireSendable(WidgetAction.self)
        wgtRequireSendable(AppActionEnvelope.self)
        wgtRequireSendable(ProjectionInvalidation.self)
        wgtRequireSendable(WidgetReloadIntent.self)

        let fixture = try Fixture()
        let projection = try fixture.projection()
        let query = try fixture.query()
        let action = try fixture.action(for: projection)

        let nonCodableTypes: [Any.Type] = [
            WidgetProjectionContext.self,
            WidgetPresentationText.self,
            WidgetApplicationSnapshot.self,
            WidgetOperationSummary.self,
            WidgetProjection.self,
            WidgetQuery.self,
            WidgetAction.self,
            AppActionEnvelope.self,
            ProjectionInvalidation.self,
            WidgetReloadIntent.self
        ]
        for type in nonCodableTypes {
            XCTAssertFalse(wgtIsCodable(type), "\(type) must not be serialized as a wire DTO")
        }

        let deviceToken = fixture.deviceID.rawValue.uuidString
        let applicationToken = fixture.installedApplicationID.rawValue.uuidString
        let operationToken = fixture.operationIdentity.operationID.rawValue.uuidString
        for description in [
            fixture.context.description,
            projection.debugDescription,
            projection.applications[0].debugDescription,
            projection.operations[0].debugDescription,
            query.debugDescription,
            action.debugDescription,
            try fixture.envelope(for: action, projection: projection).debugDescription
        ] {
            XCTAssertFalse(description.contains(deviceToken))
            XCTAssertFalse(description.contains(applicationToken))
            XCTAssertFalse(description.contains(operationToken))
            XCTAssertFalse(description.contains("com.example.private"))
        }
        XCTAssertEqual(try WidgetPresentationText("Secret-looking value").description, "WidgetPresentationText(<redacted>)")

        let fake: any WidgetBridgePort = SyntheticWidgetBridge(
            projection: projection,
            currentInstalledRevisions: [fixture.installedApplicationID: fixture.applicationRevision],
            now: fixture.now,
            monotonicNow: fixture.monotonicNow
        )
        let publishedRevision = try await fake.publish(projection, expectedRevision: 0)
        let readProjection = try await fake.read(query)
        let returnedEnvelope = try await fake.action(action)
        XCTAssertEqual(publishedRevision, projection.identity.revision)
        XCTAssertEqual(readProjection, projection)
        XCTAssertEqual(returnedEnvelope.nonce, action.nonce)
        try await fake.invalidate(try fixture.invalidation(for: projection))
    }

    func testProjectionBindsExactScopeGenerationsAndInstalledApplicationDevice() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let query = try fixture.query()
        XCTAssertEqual(
            try projection.validate(for: query, at: fixture.now, monotonicNow: fixture.monotonicNow),
            .current
        )

        let otherScope = try fixture.scope(deviceNumber: 44)
        let otherContext = try fixture.context(scope: otherScope, deviceGeneration: 44)
        let wrongScopeQuery = try fixture.query(context: otherContext)
        wgtAssertFailure(.staleGeneration) {
            _ = try projection.validate(for: wrongScopeQuery, at: fixture.now, monotonicNow: fixture.monotonicNow)
        }

        let changedGenerationContext = try fixture.context(
            scope: fixture.scope(),
            deviceGeneration: 99
        )
        let wrongGenerationQuery = try fixture.query(context: changedGenerationContext)
        wgtAssertFailure(.staleGeneration) {
            _ = try projection.validate(for: wrongGenerationQuery, at: fixture.now, monotonicNow: fixture.monotonicNow)
        }

        let missingDeviceScope = try Scope(installationID: fixture.installationID, accountID: fixture.accountID)
        XCTAssertThrowsError(try fixture.context(scope: missingDeviceScope, deviceGeneration: 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let wrongDeviceApplication = try fixture.application(number: 2, deviceID: DeviceID(rawValue: Fixture.uuid(44)))
        XCTAssertThrowsError(try fixture.projection(applications: [wrongDeviceApplication])) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testProjectionPublicationUsesMonotonicCompareAndSwapAndDuplicateIdentityChecks() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        XCTAssertNoThrow(try projection.validateForPublication(expectedRevision: 0, at: fixture.now))
        wgtAssertFailure(.staleGeneration) {
            try projection.validateForPublication(expectedRevision: 1, at: fixture.now)
        }
        XCTAssertNoThrow(try projection.validateIdempotentDuplicate(of: projection))

        let conflictingDuplicate = try fixture.projection(condition: .unknown)
        wgtAssertFailure(.integrityFailure) {
            try conflictingDuplicate.validateIdempotentDuplicate(of: projection)
        }

        let nextIdentity = fixture.identity(revision: 2)
        let nextProjection = try fixture.projection(identity: nextIdentity)
        wgtAssertFailure(.staleGeneration) {
            try nextProjection.validateForPublication(expectedRevision: 0, at: fixture.now)
        }
        XCTAssertNoThrow(try nextProjection.validateForPublication(expectedRevision: 1, at: fixture.now))
    }

    func testPublicationRejectsFutureSnapshotsAtThePortBoundaryAndPreservesExpirySemantics() async throws {
        let fixture = try Fixture()
        let priorProjection = try fixture.projection()
        XCTAssertNoThrow(try priorProjection.validateForPublication(expectedRevision: 0, at: fixture.now))

        let exactTimeProjection = try fixture.projection(generatedAt: fixture.now)
        XCTAssertNoThrow(try exactTimeProjection.validateForPublication(expectedRevision: 0, at: fixture.now))

        let futureProjection = try fixture.projection(
            generatedAt: fixture.now.addingTimeInterval(1)
        )
        XCTAssertEqual(futureProjection.freshness(at: fixture.now), .futureDated)
        wgtAssertFailure(.staleGeneration) {
            try futureProjection.validateForPublication(expectedRevision: 0, at: fixture.now)
        }

        let publisher = SyntheticWidgetBridge(
            projection: futureProjection,
            currentInstalledRevisions: [fixture.installedApplicationID: fixture.applicationRevision],
            now: fixture.now,
            monotonicNow: fixture.monotonicNow
        )
        do {
            _ = try await publisher.publish(futureProjection, expectedRevision: 0)
            XCTFail("The publication port must reject a future-dated snapshot")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        } catch {
            XCTFail("Expected a typed stale-generation failure, got \(error)")
        }

        wgtAssertFailure(.deadlineExceeded) {
            try priorProjection.validateForPublication(expectedRevision: 0, at: priorProjection.expiresAt)
        }
    }

    func testSnapshotFreshnessAndExpiryAreExplicitAtInclusiveBoundary() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let query = try fixture.query(freshness: .allowStaleDisplay)
        XCTAssertEqual(
            try projection.validate(for: query, at: fixture.now, monotonicNow: fixture.monotonicNow),
            .current
        )
        XCTAssertEqual(projection.freshness(at: fixture.expiration), .stale)
        XCTAssertEqual(
            try projection.validate(for: query, at: fixture.expiration, monotonicNow: fixture.monotonicNow),
            .stale
        )

        let currentOnly = try fixture.query(freshness: .currentOnly)
        wgtAssertFailure(.deadlineExceeded) {
            _ = try projection.validate(for: currentOnly, at: fixture.expiration, monotonicNow: fixture.monotonicNow)
        }
        XCTAssertEqual(projection.freshness(at: fixture.generatedAt.addingTimeInterval(-1)), .futureDated)
        wgtAssertFailure(.staleGeneration) {
            _ = try projection.validate(
                for: currentOnly,
                at: fixture.generatedAt.addingTimeInterval(-1),
                monotonicNow: fixture.monotonicNow
            )
        }

        let future = try fixture.projection(generatedAt: fixture.now.addingTimeInterval(1))
        let staleDisplayQuery = try fixture.query(freshness: .allowStaleDisplay)
        XCTAssertEqual(future.freshness(at: fixture.now), .futureDated)
        wgtAssertFailure(.staleGeneration) {
            _ = try future.validate(
                for: staleDisplayQuery,
                at: fixture.now,
                monotonicNow: fixture.monotonicNow
            )
        }

        wgtAssertFailure(.invalidInput) {
            _ = try fixture.projection(expiresAt: fixture.generatedAt)
        }
        wgtAssertFailure(.invalidInput) {
            _ = try fixture.projection(
                expiresAt: fixture.generatedAt.addingTimeInterval(WidgetProjection.maximumFreshnessInterval + 1)
            )
        }
    }

    func testSnapshotAndWidgetCollectionBoundsAndPresentationInputs() throws {
        let fixture = try Fixture()
        let oversizedApps = try (1...WidgetProjection.maximumApplications + 1).map {
            try fixture.application(number: UInt64($0))
        }
        wgtAssertFailure(.invalidInput) {
            _ = try fixture.projection(applications: oversizedApps)
        }

        let oversizedOperations = try (1...WidgetProjection.maximumOperations + 1).map {
            try fixture.operation(number: UInt64($0), state: .running, certainty: .unknown)
        }
        wgtAssertFailure(.invalidInput) {
            _ = try fixture.projection(operations: oversizedOperations)
        }

        XCTAssertThrowsError(try WidgetPresentationText(String(repeating: "x", count: WidgetPresentationText.maximumUTF8Count + 1)))
        XCTAssertThrowsError(try WidgetPresentationText("line one\nline two"))
        XCTAssertThrowsError(try WidgetPage(index: WidgetPage.maximumPageIndex + 1, size: 1))
        XCTAssertThrowsError(try WidgetPage(index: 0, size: WidgetPage.maximumPageSize + 1))
        XCTAssertThrowsError(try WidgetPage(index: 0, size: 0))

        let noApplications = try fixture.projection(applications: [])
        XCTAssertTrue(noApplications.applications.isEmpty)
    }

    func testApplicationRevisionsMustMatchCurrentOwnerState() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let current = [fixture.installedApplicationID: fixture.applicationRevision]
        XCTAssertNoThrow(try projection.validateInstalledApplicationRevisions(current: current))

        let changedRevision = try InstalledApplicationRevision(rawValue: fixture.applicationRevision.rawValue + 1)
        wgtAssertFailure(.staleGeneration) {
            try projection.validateInstalledApplicationRevisions(
                current: [fixture.installedApplicationID: changedRevision]
            )
        }
        wgtAssertFailure(.staleGeneration) {
            try projection.validateInstalledApplicationRevisions(current: [:])
        }

        let newerQuery = try fixture.query(minimumRevision: ProjectionRevision(rawValue: 2))
        wgtAssertFailure(.staleGeneration) {
            _ = try projection.validate(for: newerQuery, at: fixture.now, monotonicNow: fixture.monotonicNow)
        }
    }

    func testOperationSummariesKeepUnknownAndPartialDistinctFromCommittedSuccess() throws {
        let fixture = try Fixture()
        let success = try fixture.operation()
        XCTAssertEqual(success.state, .succeeded)
        XCTAssertEqual(success.certainty, .confirmed)
        XCTAssertNotNil(success.committedAt)

        XCTAssertThrowsError(try fixture.operation(
            state: .succeeded,
            certainty: .confirmed,
            includeCommitReceipt: false
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.operation(
            state: .succeeded,
            certainty: .unknown,
            includeCommitReceipt: true
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.operation(
            state: .succeeded,
            certainty: .confirmed,
            includeCommitReceipt: true,
            wrongReceiptIdentity: true
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try fixture.operation(
            state: .recoveryRequired,
            certainty: .confirmed
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }

        let unknown = try fixture.operation(
            number: 3,
            state: .recoveryRequired,
            certainty: .unknown,
            issue: .operationOutcomeUnknown
        )
        let partial = try fixture.operation(
            number: 4,
            state: .failed,
            certainty: .partial,
            issue: .operationNeedsAttention
        )
        XCTAssertEqual(unknown.certainty, .unknown)
        XCTAssertEqual(partial.certainty, .partial)
        XCTAssertNotEqual(unknown.state, .succeeded)
        XCTAssertNotEqual(partial.state, .succeeded)
    }

    func testRefreshStateAndSnapshotConditionRetainUnknownAndPartialInformation() throws {
        let fixture = try Fixture()
        let unknownOperation = try fixture.operation(
            number: 5,
            state: .recoveryRequired,
            certainty: .unknown,
            issue: .operationOutcomeUnknown
        )
        let unknownRefresh = try WidgetRefreshSummary(
            schedulingState: .unknown,
            lastOperation: unknownOperation
        )
        let unknownProjection = try fixture.projection(
            condition: .unknown,
            operations: [unknownOperation],
            refresh: unknownRefresh
        )
        XCTAssertEqual(unknownProjection.condition, .unknown)
        XCTAssertEqual(unknownProjection.refresh.lastOperation?.certainty, .unknown)

        let partialOperation = try fixture.operation(
            number: 6,
            state: .failed,
            certainty: .partial,
            issue: .operationNeedsAttention
        )
        let partialRefresh = try WidgetRefreshSummary(
            schedulingState: .unavailable,
            lastOperation: partialOperation
        )
        let partialProjection = try fixture.projection(
            condition: .partial,
            operations: [partialOperation],
            refresh: partialRefresh
        )
        XCTAssertEqual(partialProjection.condition, .partial)
        XCTAssertThrowsError(try WidgetRefreshSummary(schedulingState: .scheduled)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testQueryRejectsInvalidWidgetSelectionsPagesScopesAndExpiredDeadlines() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try WidgetQuery(
            requestID: RequestID(rawValue: Fixture.uuid(801)),
            context: fixture.context,
            kind: .appDetail,
            instance: WidgetInstanceIdentity(rawValue: Fixture.uuid(802)),
            selectedInstalledApplicationID: nil,
            deadline: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.query(kind: .activeApplications, selectedID: fixture.installedApplicationID)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.query(kind: .appDetail, page: try WidgetPage(index: 0, size: 10))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let projection = try fixture.projection()
        let missingAppQuery = try fixture.query(selectedID: InstalledAppID(rawValue: Fixture.uuid(99_999)))
        wgtAssertFailure(.staleGeneration) {
            _ = try projection.validate(for: missingAppQuery, at: fixture.now, monotonicNow: fixture.monotonicNow)
        }
        let expiredQuery = try fixture.query(deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 50)))
        wgtAssertFailure(.deadlineExceeded) {
            _ = try projection.validate(for: expiredQuery, at: fixture.now, monotonicNow: fixture.monotonicNow)
        }
    }

    func testDuplicateReadReloadInvalidationAndSnapshotRequestsAreIdempotentOrConflict() throws {
        let fixture = try Fixture()
        let query = try fixture.query()
        XCTAssertNoThrow(try query.validateIdempotentDuplicate(of: query))
        let conflictingQuery = try fixture.query(kind: .appDetail, minimumRevision: ProjectionRevision(rawValue: 2))
        wgtAssertFailure(.integrityFailure) {
            try conflictingQuery.validateIdempotentDuplicate(of: query)
        }

        let projection = try fixture.projection()
        XCTAssertNoThrow(try projection.validateIdempotentDuplicate(of: projection))
        let reload = try fixture.reloadIntent(for: projection)
        XCTAssertNoThrow(try reload.validateIdempotentDuplicate(of: reload))
        let conflictingReload = try fixture.reloadIntent(for: projection, reason: .expiryTransition)
        wgtAssertFailure(.integrityFailure) {
            try conflictingReload.validateIdempotentDuplicate(of: reload)
        }
        let invalidation = try fixture.invalidation(for: projection)
        XCTAssertNoThrow(try invalidation.validateIdempotentDuplicate(of: invalidation))
        let conflictingInvalidation = try fixture.invalidation(for: projection, reason: .recovery)
        wgtAssertFailure(.integrityFailure) {
            try conflictingInvalidation.validateIdempotentDuplicate(of: invalidation)
        }

        wgtAssertFailure(.staleGeneration) {
            try projection.validateIdempotentDuplicate(of: fixture.projection(identity: fixture.identity(revision: 2)))
        }
    }

    func testWidgetInteractionsCreateExpiringNavigationOnlyEnvelopesAndRevalidateAuthority() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        XCTAssertTrue(WidgetActionKind.allCases.allSatisfy(\.isNavigationOnly))
        XCTAssertEqual(WidgetActionKind.allCases, [
            .openApplication,
            .openActiveApplications,
            .openUpdates,
            .openRefreshConfirmation
        ])

        let action = try fixture.action(for: projection)
        let revisions = [fixture.installedApplicationID: fixture.applicationRevision]
        XCTAssertNoThrow(try action.validate(
            against: projection,
            currentContext: fixture.context,
            currentInstalledRevisions: revisions,
            at: fixture.now,
            monotonicNow: fixture.monotonicNow
        ))
        let envelope = try fixture.envelope(for: action, projection: projection)
        XCTAssertEqual(envelope.nonce, action.nonce)
        XCTAssertEqual(envelope.kind, .openApplication)
        XCTAssertEqual(envelope.selection, .installedApplication(fixture.installedApplicationID))
        XCTAssertEqual(envelope.expiresAt, action.expiresAt)
        XCTAssertNoThrow(try envelope.validate(
            currentContext: fixture.context,
            currentProjection: projection,
            currentInstalledRevisions: revisions,
            at: fixture.now
        ))

        let otherContext = try fixture.context(scope: fixture.scope(deviceNumber: 8), deviceGeneration: 8)
        wgtAssertFailure(.staleGeneration) {
            try action.validate(
                against: projection,
                currentContext: otherContext,
                currentInstalledRevisions: revisions,
                at: fixture.now,
                monotonicNow: fixture.monotonicNow
            )
        }
        let changedRevision = try InstalledApplicationRevision(rawValue: fixture.applicationRevision.rawValue + 1)
        wgtAssertFailure(.staleGeneration) {
            try envelope.validate(
                currentContext: fixture.context,
                currentProjection: projection,
                currentInstalledRevisions: [fixture.installedApplicationID: changedRevision],
                at: fixture.now
            )
        }
        wgtAssertFailure(.deadlineExceeded) {
            try action.validate(
                against: projection,
                currentContext: fixture.context,
                currentInstalledRevisions: revisions,
                at: action.expiresAt,
                monotonicNow: fixture.monotonicNow
            )
        }

        XCTAssertThrowsError(try WidgetAction(
            nonce: RouteNonce(id: Fixture.uuid(1)),
            kind: .openApplication,
            selection: .none,
            context: fixture.context,
            projectionIdentity: projection.identity,
            expiresAt: fixture.now.addingTimeInterval(60),
            deadline: fixture.deadline
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testAppActionEnvelopeRevalidatesCurrentActionSupportAndPrivateAuthority() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let action = try fixture.action(for: projection)
        let envelope = try fixture.envelope(for: action, projection: projection)
        let revisions = [fixture.installedApplicationID: fixture.applicationRevision]

        XCTAssertNoThrow(try envelope.validate(
            currentContext: fixture.context,
            currentProjection: projection,
            currentInstalledRevisions: revisions,
            at: fixture.now
        ))

        let unsupportedProjection = try fixture.projection(supportedActions: [.openActiveApplications])
        wgtAssertFailure(.unavailable) {
            try envelope.validate(
                currentContext: fixture.context,
                currentProjection: unsupportedProjection,
                currentInstalledRevisions: revisions,
                at: fixture.now
            )
        }

        let otherContext = try fixture.context(scope: fixture.scope(deviceNumber: 8), deviceGeneration: 8)
        wgtAssertFailure(.staleGeneration) {
            try envelope.validate(
                currentContext: otherContext,
                currentProjection: projection,
                currentInstalledRevisions: revisions,
                at: fixture.now
            )
        }

        let newerProjection = try fixture.projection(
            identity: fixture.identity(revision: 2),
            includeReload: false
        )
        wgtAssertFailure(.staleGeneration) {
            try envelope.validate(
                currentContext: fixture.context,
                currentProjection: newerProjection,
                currentInstalledRevisions: revisions,
                at: fixture.now
            )
        }

        wgtAssertFailure(.deadlineExceeded) {
            try envelope.validate(
                currentContext: fixture.context,
                currentProjection: projection,
                currentInstalledRevisions: revisions,
                at: envelope.expiresAt
            )
        }

        let changedRevision = try InstalledApplicationRevision(rawValue: fixture.applicationRevision.rawValue + 1)
        wgtAssertFailure(.staleGeneration) {
            try envelope.validate(
                currentContext: fixture.context,
                currentProjection: projection,
                currentInstalledRevisions: [fixture.installedApplicationID: changedRevision],
                at: fixture.now
            )
        }
    }

    func testActionAndEnvelopeRejectStaleProjectionRevisionUnsupportedActionAndCancellation() async throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let currentRevisions = [fixture.installedApplicationID: fixture.applicationRevision]
        let wrongIdentityAction = try WidgetAction(
            nonce: RouteNonce(id: Fixture.uuid(222)),
            kind: .openApplication,
            selection: .installedApplication(fixture.installedApplicationID),
            context: fixture.context,
            projectionIdentity: fixture.identity(revision: 2),
            expiresAt: fixture.now.addingTimeInterval(100),
            deadline: fixture.deadline
        )
        wgtAssertFailure(.staleGeneration) {
            try wrongIdentityAction.validate(
                against: projection,
                currentContext: fixture.context,
                currentInstalledRevisions: currentRevisions,
                at: fixture.now,
                monotonicNow: fixture.monotonicNow
            )
        }

        let unsupportedProjection = try fixture.projection(supportedActions: [.openActiveApplications])
        let supportedByValueOnly = try fixture.action(for: projection)
        wgtAssertFailure(.unavailable) {
            try supportedByValueOnly.validate(
                against: unsupportedProjection,
                currentContext: fixture.context,
                currentInstalledRevisions: currentRevisions,
                at: fixture.now,
                monotonicNow: fixture.monotonicNow
            )
        }

        let query = try fixture.query()
        let cancellationCode = await Task<FailureCode?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try query.validate(currentContext: fixture.context, at: fixture.monotonicNow)
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil
            }
        }.value
        XCTAssertEqual(cancellationCode, .cancelled)
    }

    func testReloadAndInvalidationValidateGenerationRevisionExpiryAndDeadline() throws {
        let fixture = try Fixture()
        let projection = try fixture.projection()
        let reload = try fixture.reloadIntent(for: projection)
        XCTAssertNoThrow(try reload.validate(for: projection, at: fixture.now))
        wgtAssertFailure(.deadlineExceeded) {
            try reload.validate(for: projection, at: reload.expiresAt)
        }

        let invalidation = try fixture.invalidation(for: projection)
        XCTAssertNoThrow(try invalidation.validate(
            currentContext: fixture.context,
            currentIdentity: projection.identity,
            at: fixture.monotonicNow
        ))
        wgtAssertFailure(.staleGeneration) {
            try invalidation.validate(
                currentContext: fixture.context,
                currentIdentity: fixture.identity(revision: 2),
                at: fixture.monotonicNow
            )
        }
        wgtAssertFailure(.deadlineExceeded) {
            try invalidation.validate(
                currentContext: fixture.context,
                currentIdentity: projection.identity,
                at: MonotonicInstant(uptimeNanoseconds: 101)
            )
        }
    }

    func testWidgetSharedWirePackageRemainsIsolatedFromDomainAndInfrastructure() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repositoryRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packages = repositoryRoot.appendingPathComponent("Packages", isDirectory: true)
        let sharedPackage = packages.appendingPathComponent("ByStoreWidgetShared", isDirectory: true)
        let sharedManifest = try String(
            contentsOf: sharedPackage.appendingPathComponent("Package.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(sharedManifest.contains(".package("))
        XCTAssertFalse(sharedManifest.contains("ByStoreDomain"))
        XCTAssertFalse(sharedManifest.contains("ByStoreInfrastructure"))

        guard let enumerator = FileManager.default.enumerator(
            at: sharedPackage.appendingPathComponent("Sources", isDirectory: true),
            includingPropertiesForKeys: nil
        ) else {
            XCTFail("WidgetShared sources should be present in the repository")
            return
        }
        for case let source as URL in enumerator where source.pathExtension == "swift" {
            let contents = try String(contentsOf: source, encoding: .utf8)
            XCTAssertFalse(contents.contains("import ByStoreDomain"), source.path)
            XCTAssertFalse(contents.contains("import ByStoreInfrastructure"), source.path)
        }

        let domainManifest = try String(
            contentsOf: packages.appendingPathComponent("ByStoreDomain/Package.swift"),
            encoding: .utf8
        )
        let contractSource = try String(
            contentsOf: packages.appendingPathComponent(
                "ByStoreDomain/Sources/Operations/WidgetBridgePort.swift"
            ),
            encoding: .utf8
        )
        XCTAssertFalse(domainManifest.contains("ByStoreWidgetShared"))
        XCTAssertFalse(contractSource.contains("import ByStoreWidgetShared"))
    }
}

private struct Fixture {
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let deviceID = DeviceID(rawValue: Self.uuid(3))
    let installedApplicationID = InstalledAppID(rawValue: Self.uuid(101))
    let applicationRevision = try! InstalledApplicationRevision(rawValue: 7)
    let generatedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let expiration = Date(timeIntervalSince1970: 1_800_086_400)
    let now = Date(timeIntervalSince1970: 1_800_000_100)
    let monotonicNow = MonotonicInstant(uptimeNanoseconds: 50)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let generations = ContextGenerations(
        account: AccountGeneration(rawValue: 2),
        device: DeviceGeneration(rawValue: 3)
    )
    let context: WidgetProjectionContext

    init() throws {
        let initialScope = try Scope(
            installationID: installationID,
            accountID: accountID,
            deviceID: deviceID
        )
        context = try WidgetProjectionContext(
            scope: initialScope,
            scopeGeneration: ScopeGeneration(rawValue: 5),
            generations: generations
        )
    }

    var operationIdentity: OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(201)),
            attemptID: AttemptID(rawValue: Self.uuid(202))
        )
    }

    func scope(deviceNumber: UInt64 = 3) throws -> Scope {
        try Scope(
            installationID: installationID,
            accountID: accountID,
            deviceID: DeviceID(rawValue: Self.uuid(deviceNumber))
        )
    }

    func context(scope: Scope, deviceGeneration: UInt64) throws -> WidgetProjectionContext {
        try WidgetProjectionContext(
            scope: scope,
            scopeGeneration: ScopeGeneration(rawValue: 5),
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 2),
                device: DeviceGeneration(rawValue: deviceGeneration)
            )
        )
    }

    func identity(revision: UInt64 = 1, schemaVersion: UInt32 = WidgetProjection.currentSchemaVersion) -> WidgetProjectionIdentity {
        WidgetProjectionIdentity(
            revision: ProjectionRevision(rawValue: revision),
            schemaVersion: schemaVersion
        )
    }

    func application(
        number: UInt64 = 1,
        deviceID: DeviceID? = nil,
        revision: InstalledApplicationRevision? = nil,
        activity: WidgetApplicationActivity = .active,
        expiresAt: Date? = nil
    ) throws -> WidgetApplicationSnapshot {
        let appID = number == 1 ? installedApplicationID : InstalledAppID(rawValue: Self.uuid(100 + number))
        let appRevision: InstalledApplicationRevision
        if let revision {
            appRevision = revision
        } else if number == 1 {
            appRevision = applicationRevision
        } else {
            appRevision = try InstalledApplicationRevision(rawValue: number == 0 ? 1 : number)
        }
        let key = InstalledApplicationKey(
            deviceID: deviceID ?? self.deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "com.example.private.app\(number)")
        )
        let digest = try SHA256Digest(bytes: Data(repeating: UInt8(number % 255), count: 32))
        return try WidgetApplicationSnapshot(
            installedApplicationID: appID,
            key: key,
            revision: appRevision,
            displayName: WidgetPresentationText("Example App \(number)"),
            icon: WidgetIconReference(digest: digest, pixelWidth: 180, pixelHeight: 180),
            installedVersion: ReleaseVersion(rawValue: "1.0"),
            expiresAt: expiresAt ?? base.addingTimeInterval(60 * 60 * 24 * 3),
            activity: activity,
            updateStatus: .available(ReleaseVersion(rawValue: "2.0"))
        )
    }

    func operation(
        number: UInt64 = 1,
        state: OperationState = .succeeded,
        certainty: EffectCertainty = .confirmed,
        issue: WidgetPublicIssue? = nil,
        includeCommitReceipt: Bool? = nil,
        wrongReceiptIdentity: Bool = false
    ) throws -> WidgetOperationSummary {
        let identity = number == 1
            ? operationIdentity
            : OperationIdentity(
                operationID: OperationID(rawValue: Self.uuid(200 + number)),
                attemptID: AttemptID(rawValue: Self.uuid(300 + number))
            )
        let shouldCommit = includeCommitReceipt ?? (state == .succeeded)
        let receipt: OperationCommitReceipt?
        if shouldCommit {
            let digest = try SHA256Digest(bytes: Data(repeating: 0xA7, count: 32))
            let receiptIdentity = wrongReceiptIdentity
                ? OperationIdentity(
                    operationID: OperationID(rawValue: Self.uuid(900)),
                    attemptID: AttemptID(rawValue: Self.uuid(901))
                )
                : identity
            receipt = OperationCommitReceipt(
                operationID: receiptIdentity.operationID,
                attemptID: receiptIdentity.attemptID,
                planVersion: OperationPlanVersion(revision: 1, digest: digest),
                observedEffectIDs: [],
                outcomeDigest: digest,
                committedAt: now
            )
        } else {
            receipt = nil
        }
        return try WidgetOperationSummary(
            identity: identity,
            kind: .update,
            state: state,
            certainty: certainty,
            scope: scope(),
            scopeGeneration: ScopeGeneration(rawValue: 5),
            generations: generations,
            commitReceipt: receipt,
            issue: issue
        )
    }

    func projection(
        identity: WidgetProjectionIdentity? = nil,
        context: WidgetProjectionContext? = nil,
        generatedAt: Date? = nil,
        expiresAt: Date? = nil,
        condition: WidgetProjectionCondition = .partial,
        applications: [WidgetApplicationSnapshot]? = nil,
        operations: [WidgetOperationSummary]? = nil,
        refresh: WidgetRefreshSummary? = nil,
        issues: [WidgetPublicIssue] = [.updateCheckUnavailable],
        supportedActions: Set<WidgetActionKind> = [
            .openApplication,
            .openActiveApplications,
            .openUpdates,
            .openRefreshConfirmation
        ],
        includeReload: Bool = true
    ) throws -> WidgetProjection {
        let resolvedIdentity = identity ?? self.identity()
        let resolvedContext = context ?? self.context
        let resolvedGeneratedAt = generatedAt ?? self.generatedAt
        let resolvedExpiresAt = expiresAt ?? self.expiration
        let resolvedOperations: [WidgetOperationSummary]
        if let operations {
            resolvedOperations = operations
        } else {
            resolvedOperations = [try operation()]
        }
        let resolvedRefresh: WidgetRefreshSummary
        if let refresh {
            resolvedRefresh = refresh
        } else {
            resolvedRefresh = try WidgetRefreshSummary(
                schedulingState: .scheduled,
                nextScheduledAt: base.addingTimeInterval(60 * 60 * 2),
                lastOperation: resolvedOperations.first
            )
        }
        let reload = includeReload
            ? try reloadIntent(
                for: resolvedIdentity,
                context: resolvedContext,
                notBefore: base.addingTimeInterval(300),
                expiresAt: base.addingTimeInterval(3_600)
            )
            : nil
        return try WidgetProjection(
            identity: resolvedIdentity,
            context: resolvedContext,
            generatedAt: resolvedGeneratedAt,
            expiresAt: resolvedExpiresAt,
            condition: condition,
            applications: applications ?? [try application()],
            operations: resolvedOperations,
            refresh: resolvedRefresh,
            issues: issues,
            supportedActions: supportedActions,
            reloadIntent: reload
        )
    }

    func query(
        context: WidgetProjectionContext? = nil,
        kind: WidgetKind = .appDetail,
        selectedID: InstalledAppID? = nil,
        page: WidgetPage? = nil,
        minimumRevision: ProjectionRevision? = ProjectionRevision(rawValue: 1),
        freshness: WidgetFreshnessRequirement = .currentOnly,
        deadline: MonotonicDeadline? = nil
    ) throws -> WidgetQuery {
        try WidgetQuery(
            requestID: RequestID(rawValue: Self.uuid(401)),
            context: context ?? self.context,
            kind: kind,
            instance: WidgetInstanceIdentity(rawValue: Self.uuid(402)),
            selectedInstalledApplicationID: kind != .activeApplications
                ? (selectedID ?? installedApplicationID)
                : selectedID,
            page: page,
            minimumRevision: minimumRevision,
            freshnessRequirement: freshness,
            deadline: deadline ?? self.deadline
        )
    }

    func reloadIntent(
        for projection: WidgetProjection,
        reason: WidgetReloadReason = .projectionChanged
    ) throws -> WidgetReloadIntent {
        try reloadIntent(
            for: projection.identity,
            context: projection.context,
            reason: reason,
            notBefore: base.addingTimeInterval(300),
            expiresAt: base.addingTimeInterval(3_600)
        )
    }

    func reloadIntent(
        for identity: WidgetProjectionIdentity,
        context: WidgetProjectionContext,
        reason: WidgetReloadReason = .projectionChanged,
        notBefore: Date,
        expiresAt: Date
    ) throws -> WidgetReloadIntent {
        try WidgetReloadIntent(
            requestID: RequestID(rawValue: Self.uuid(501)),
            context: context,
            projectionIdentity: identity,
            reason: reason,
            notBefore: notBefore,
            expiresAt: expiresAt
        )
    }

    func invalidation(
        for projection: WidgetProjection,
        reason: ProjectionInvalidationReason = .contentChanged
    ) throws -> ProjectionInvalidation {
        try ProjectionInvalidation(
            requestID: RequestID(rawValue: Self.uuid(601)),
            context: projection.context,
            expectedRevision: projection.identity.revision,
            reason: reason,
            deadline: deadline
        )
    }

    func action(for projection: WidgetProjection) throws -> WidgetAction {
        try WidgetAction(
            nonce: RouteNonce(id: Self.uuid(701)),
            kind: .openApplication,
            selection: .installedApplication(installedApplicationID),
            context: projection.context,
            projectionIdentity: projection.identity,
            expiresAt: min(expiration, projection.expiresAt),
            deadline: deadline
        )
    }

    func envelope(for action: WidgetAction, projection: WidgetProjection) throws -> AppActionEnvelope {
        try AppActionEnvelope(
            validating: action,
            against: projection,
            currentContext: projection.context,
            currentInstalledRevisions: [installedApplicationID: applicationRevision],
            at: now,
            monotonicNow: monotonicNow
        )
    }

    private func reloadIntent(
        for identity: WidgetProjectionIdentity,
        context: WidgetProjectionContext,
        notBefore: Date,
        expiresAt: Date
    ) throws -> WidgetReloadIntent {
        try reloadIntent(
            for: identity,
            context: context,
            reason: .projectionChanged,
            notBefore: notBefore,
            expiresAt: expiresAt
        )
    }

    static func uuid(_ value: UInt64) -> UUID {
        UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012llx", value))")!
    }
}

private struct SyntheticWidgetBridge: WidgetBridgePort {
    let projection: WidgetProjection
    let currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision]
    let now: Date
    let monotonicNow: MonotonicInstant

    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        try snapshot.validateForPublication(expectedRevision: expectedRevision, at: now)
        return snapshot.identity.revision
    }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        _ = try projection.validate(for: request, at: now, monotonicNow: monotonicNow)
        return projection
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        try AppActionEnvelope(
            validating: input,
            against: projection,
            currentContext: projection.context,
            currentInstalledRevisions: currentInstalledRevisions,
            at: now,
            monotonicNow: monotonicNow
        )
    }

    func invalidate(_ reason: ProjectionInvalidation) async throws {
        try reason.validate(
            currentContext: projection.context,
            currentIdentity: projection.identity,
            at: monotonicNow
        )
    }
}

private func wgtRequireSendable<Value: Sendable>(_ type: Value.Type) {}

private func wgtIsCodable(_ type: Any.Type) -> Bool {
    type is any Encodable.Type && type is any Decodable.Type
}

private func wgtAssertFailure(
    _ code: FailureCode,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ body: () throws -> Void
) {
    XCTAssertThrowsError(try body(), file: file, line: line) {
        XCTAssertEqual(($0 as? Failure)?.code, code, file: file, line: line)
    }
}
