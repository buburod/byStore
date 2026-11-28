import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCFG0021Tests: XCTestCase {
    func testM16ValuesAreSendableAndOSOrSessionScopesAreNotCFGScopes() {
        requireSendable(M16WidgetConfiguration.self)
        requireSendable(M16WidgetOwnerProjection.self)
        requireSendable(M16ApplicationSelection.self)
        requireSendable(M16WidgetInstanceRoute.self)
        requireSendable(M16WidgetPaginationState.self)
        requireSendable(M16PaginationDirection.self)

        XCTAssertFalse(SettingScopeKind.allCases.contains { $0.rawValue == "session" })
        XCTAssertFalse(SettingScopeKind.allCases.contains { $0.rawValue == "osConfiguration" })
        XCTAssertEqual(M16WidgetConfiguration.defaultNumericWidgetID, 1)
        XCTAssertEqual(M16PaginationDirection.allCases.map(\.rawValue), ["up", "down"])
    }

    func testHistoricalM16KeysRemainOpaqueCompatibilityDataDuringUnrelatedCFGValidation() throws {
        let installationID = InstallationID(rawValue: M16Fixture.uuid(60))
        let scope = try SettingScope(installationID: installationID)
        let generation = ContextGenerations()
        let entries = try [
            ConfigurationCompatibilityEntry(
                legacyKey: "SelectAppIntent.app",
                value: SettingValue(string: M16Fixture.privateIDSentinel)
            ),
            ConfigurationCompatibilityEntry(
                legacyKey: "WidgetUpdateIntent.ID",
                value: SettingValue(integer: 1)
            ),
            ConfigurationCompatibilityEntry(
                legacyKey: "PaginationIntent.direction",
                value: SettingValue(string: "down")
            )
        ]
        let current = try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 1)
            ),
            scope: scope,
            settings: [],
            compatibilityEntries: entries
        )
        let operationID = OperationID(rawValue: M16Fixture.uuid(61))
        let context = try FrozenContext(
            operationID: operationID,
            scope: scope.identity,
            configurationRevision: current.revision,
            generations: generation,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_800_000_200)),
            interactionPolicy: .foreground
        )
        let candidate = try ConfigurationCandidate(
            scope: scope,
            baseSnapshotID: current.id,
            context: context,
            entries: [SettingCandidateEntry(
                identifier: "SET-040",
                value: SettingCandidateValue(settingValue: SettingValue(boolean: false))
            )]
        )
        let schema = try SettingSchema(descriptors: M01Settings.configurationDescriptors())
        let result = try schema.validate(
            candidate,
            against: current,
            expectedRevision: current.revision.rawValue,
            currentGenerations: generation,
            at: Date(timeIntervalSince1970: 1_800_000_100)
        )

        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.proposedSnapshot?.compatibilityEntries, entries)
        XCTAssertNil(result.proposedSnapshot?.setting(try SettingID("SET-132")))
        XCTAssertNil(result.proposedSnapshot?.setting(try SettingID("SET-133")))
        XCTAssertNil(result.proposedSnapshot?.setting(try SettingID("SET-134")))
        let proposedIDs = Set(result.proposedSnapshot?.settings.map { $0.identity.id.rawValue } ?? [])
        XCTAssertTrue(proposedIDs.contains("SET-040"))
        XCTAssertTrue(proposedIDs.isDisjoint(with: ["SET-132", "SET-133", "SET-134"]))
        let diagnostics = [
            String(describing: current), String(reflecting: current),
            String(describing: entries[0]), String(reflecting: entries[0])
        ].joined(separator: " ")
        XCTAssertFalse(diagnostics.contains(M16Fixture.privateIDSentinel))
    }

    func testSET132ResolvesOnlyAnOpaqueIDInTheCurrentWidgetProjection() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 8, applications: [fixture.application])
        let configuration = M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        )

        let owner = try configuration.project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )

        XCTAssertEqual(owner.applicationSelection, .resolved(fixture.application))
        XCTAssertEqual(owner.selectedInstalledApplicationID, fixture.application.installedApplicationID)
        XCTAssertEqual(owner.context, source.context)
        XCTAssertEqual(owner.sourceProjectionIdentity, source.identity)
        XCTAssertEqual(owner.route.instance, fixture.instance)
        XCTAssertEqual(owner.route.kind, .appDetail)
        XCTAssertEqual(owner.route.numericWidgetID, 1)
        XCTAssertEqual(owner.route.context, source.context)
        XCTAssertEqual(owner.route.projectionIdentity, source.identity)
    }

    func testSET132MissingOrUninstalledSelectionUsesFallbackWithoutAuthority() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 9, applications: [fixture.application])
        let unknownID = InstalledAppID(rawValue: M16Fixture.uuid(999))

        let missing = try M16WidgetConfiguration().project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )
        let unavailable = try M16WidgetConfiguration(
            selectedInstalledApplicationID: unknownID
        ).project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .lockScreenText,
            instance: fixture.instance
        )
        let list = try M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        ).project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .activeApplications,
            instance: fixture.instance
        )

        XCTAssertEqual(missing.applicationSelection, .fallback)
        XCTAssertEqual(unavailable.applicationSelection, .fallback)
        XCTAssertEqual(list.applicationSelection, .notApplicable)
        XCTAssertTrue(source.supportedActions.isEmpty)
        XCTAssertEqual(source.applications, [fixture.application])
    }

    func testSET132ProjectionIsBoundToCurrentContextGenerationAndRevision() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 10, applications: [fixture.application])
        let expected = try fixture.context(scopeGeneration: 6)

        XCTAssertThrowsError(try M16WidgetConfiguration().project(
            from: source,
            currentContext: expected,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let oldProjection = try M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        ).project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )
        let newSource = try fixture.projection(revision: 11, applications: [fixture.application])
        let newProjection = try M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        ).project(
            from: newSource,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )

        XCTAssertEqual(oldProjection.sourceProjectionIdentity.revision.rawValue, 10)
        XCTAssertEqual(newProjection.sourceProjectionIdentity.revision.rawValue, 11)
        XCTAssertEqual(oldProjection.applicationSelection, .resolved(fixture.application))
    }

    func testSET132RejectsFutureDatedSourceButKeepsExpiredLastGoodDisplayAvailable() throws {
        let fixture = try M16Fixture()
        let selectedID = fixture.application.installedApplicationID
        let futureSource = try fixture.projection(
            revision: 10,
            applications: [fixture.application],
            generatedAt: Date(timeIntervalSince1970: 1_800_000_101),
            expiresAt: Date(timeIntervalSince1970: 1_800_000_701)
        )

        XCTAssertEqual(futureSource.freshness(at: Date(timeIntervalSince1970: 1_800_000_100)), .futureDated)
        XCTAssertThrowsError(try M16WidgetConfiguration(selectedInstalledApplicationID: selectedID).project(
            from: futureSource,
            currentContext: fixture.context,
            at: Date(timeIntervalSince1970: 1_800_000_100),
            kind: .appDetail,
            instance: fixture.instance
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let expiredSource = try fixture.projection(
            revision: 11,
            applications: [fixture.application],
            generatedAt: Date(timeIntervalSince1970: 1_799_999_500),
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(expiredSource.freshness(at: Date(timeIntervalSince1970: 1_800_000_000)), .stale)
        let historical = try M16WidgetConfiguration(selectedInstalledApplicationID: selectedID).project(
            from: expiredSource,
            currentContext: fixture.context,
            at: Date(timeIntervalSince1970: 1_800_000_000),
            kind: .appDetail,
            instance: fixture.instance
        )
        XCTAssertEqual(historical.applicationSelection, .resolved(fixture.application))
        XCTAssertEqual(historical.sourceProjectionIdentity, expiredSource.identity)
        XCTAssertEqual(historical.sourceFreshness, .stale)
    }

    func testSET132SelectionPreservesAllSupportedProjectionAvailabilityConditions() throws {
        let fixture = try M16Fixture()
        let configuration = M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        )
        for (index, condition) in WidgetProjectionCondition.allCases.enumerated() {
            let source = try fixture.projection(
                revision: UInt64(index) + 20,
                applications: [fixture.application],
                condition: condition
            )
            let owner = try configuration.project(
                from: source,
                currentContext: fixture.context,
                at: fixture.now,
                kind: .appDetail,
                instance: fixture.instance
            )
            XCTAssertEqual(owner.applicationSelection, .resolved(fixture.application))
            XCTAssertEqual(owner.sourceProjectionIdentity, source.identity)
            XCTAssertEqual(owner.sourceCondition, condition)
            XCTAssertEqual(owner.sourceFreshness, .current)
        }

        let empty = try fixture.projection(revision: 31, applications: [], condition: .unavailable)
        let fallback = try M16WidgetConfiguration(selectedInstalledApplicationID: fixture.application.installedApplicationID)
            .project(from: empty, currentContext: fixture.context, at: fixture.now, kind: .appDetail, instance: fixture.instance)
        XCTAssertEqual(fallback.applicationSelection, .fallback)
        XCTAssertEqual(fallback.sourceCondition, .unavailable)
    }

    func testSET133PreservesOptionalOSValueAndUsesDefaultOneWithoutAClaimedRange() {
        XCTAssertNil(M16WidgetConfiguration().numericWidgetID)
        XCTAssertEqual(M16WidgetConfiguration().effectiveNumericWidgetID, 1)
        XCTAssertEqual(M16WidgetConfiguration(numericWidgetID: 0).effectiveNumericWidgetID, 0)
        XCTAssertEqual(M16WidgetConfiguration(numericWidgetID: Int64.min).effectiveNumericWidgetID, .min)
        XCTAssertEqual(M16WidgetConfiguration(numericWidgetID: Int64.max).effectiveNumericWidgetID, .max)
    }

    func testSET133NumericIDIsNotTreatedAsStableWidgetIdentity() throws {
        let fixture = try M16Fixture()
        let first = try fixture.route(
            kind: .activeApplications,
            instance: WidgetInstanceIdentity(rawValue: M16Fixture.uuid(40))
        )
        let second = try fixture.route(
            kind: .activeApplications,
            instance: WidgetInstanceIdentity(rawValue: M16Fixture.uuid(41))
        )

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.numericWidgetID, second.numericWidgetID)
        XCTAssertNotEqual(first.instance, second.instance)
    }

    func testSET134AcceptsOnlyExactBoundedUpAndDownValues() {
        XCTAssertEqual(M16PaginationDirection.parse("up"), .up)
        XCTAssertEqual(M16PaginationDirection.parse("down"), .down)

        for invalid in ["", "UP", "Down", " up", "down ", "next", String(repeating: "x", count: 1_000_000)] {
            XCTAssertNil(M16PaginationDirection.parse(invalid))
        }
    }

    func testSET134MovesWithinTheBoundedApplicationPagesAndKeepsBoundaryState() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 30, applications: fixture.applications(count: 5))
        let route = try fixture.route(kind: .activeApplications, projection: source)
        let first = M16WidgetPaginationState(route: route, page: try WidgetPage(index: 0, size: 2))
        let second = try applyPagination("down", projection: source, to: first)
        let third = try applyPagination("down", projection: source, to: second)
        let last = try applyPagination("down", projection: source, to: third)
        let previous = try applyPagination("up", projection: source, to: last)
        let atFirst = try applyPagination("up", projection: source, to: first)

        XCTAssertEqual(second.page.index, 1)
        XCTAssertEqual(third.page.index, 2)
        XCTAssertEqual(last.page.index, 2, "The last page is a no-op boundary.")
        XCTAssertEqual(previous.page.index, 1)
        XCTAssertEqual(atFirst, first, "The first page is a no-op boundary.")
        XCTAssertEqual(first.page.index, 0, "Earlier immutable session state is unchanged.")
        XCTAssertEqual(last.route, route)

        let maximumProjection = try fixture.projection(
            revision: 31,
            applications: fixture.applications(count: WidgetProjection.maximumApplications)
        )
        let maximumRoute = try fixture.route(kind: .activeApplications, projection: maximumProjection)
        let maximumCount = try applyPagination(
            "down",
            projection: maximumProjection,
            to: M16WidgetPaginationState(route: maximumRoute, page: try WidgetPage(index: 3, size: 64))
        )
        XCTAssertEqual(maximumCount.page.index, 3)
    }

    func testSET134InvalidDirectionAndNonPaginatedKindAreNoOps() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 32, applications: fixture.applications(count: 5))
        let route = try fixture.route(kind: .activeApplications, projection: source)
        let state = M16WidgetPaginationState(
            route: route,
            page: try WidgetPage(index: 1, size: 2)
        )

        for direction in ["", "UP", "down ", String(repeating: "z", count: 4_096)] {
            XCTAssertEqual(
                try applyPagination(direction, projection: source, to: state),
                state
            )
        }

        let detailRoute = try fixture.route(kind: .appDetail, projection: source)
        let detailState = M16WidgetPaginationState(route: detailRoute, page: try WidgetPage(index: 0, size: 2))
        XCTAssertEqual(
            try applyPagination("down", projection: source, to: detailState),
            detailState
        )
    }

    func testSET134RejectsMismatchedRoutesStalePagesAndOversizedProjection() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 33, applications: fixture.applications(count: 3))
        let route = try fixture.route(kind: .activeApplications, projection: source)
        let state = M16WidgetPaginationState(route: route, page: try WidgetPage(index: 0, size: 1))
        let otherInstanceRoute = try fixture.route(
            kind: .activeApplications,
            projection: source,
            instance: WidgetInstanceIdentity(rawValue: M16Fixture.uuid(77))
        )

        XCTAssertThrowsError(try applyPagination(
            "down", projection: source, route: otherInstanceRoute, to: state
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.projection(
            revision: 34,
            applications: fixture.applications(count: WidgetProjection.maximumApplications + 1)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let staleSource = try fixture.projection(revision: 35, applications: fixture.applications(count: 3))
        let staleRoute = try fixture.route(kind: .activeApplications, projection: staleSource)
        let stalePage = M16WidgetPaginationState(route: staleRoute, page: try WidgetPage(index: 2, size: 2))
        XCTAssertThrowsError(try applyPagination(
            "down", projection: staleSource, to: stalePage
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let changedContext = try fixture.context(scopeGeneration: 6)
        XCTAssertThrowsError(try M16Settings.applyingPagination(
            direction: "down",
            route: route,
            currentContext: changedContext,
            projection: source,
            currentProjectionIdentity: route.projectionIdentity,
            at: fixture.now,
            to: state
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertEqual(state.page.index, 0)
    }

    func testSET134RejectsProjectionCountThatConflictsWithTheBoundRoute() throws {
        let fixture = try M16Fixture()
        let emptySource = try fixture.projection(revision: 19, applications: [])
        let route = try M16WidgetConfiguration().project(
            from: emptySource,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .activeApplications,
            instance: fixture.instance
        ).route
        let state = M16WidgetPaginationState(route: route, page: try WidgetPage(index: 0, size: 1))

        XCTAssertThrowsError(try M16Settings.applyingPagination(
            direction: "down",
            route: route,
            currentContext: fixture.context,
            projection: try fixture.projection(revision: 19, applications: fixture.applications(count: 1)),
            currentProjectionIdentity: emptySource.identity,
            at: fixture.now,
            to: state
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertEqual(state.page.index, 0)
    }

    func testWidgetPagePublicConstructorEnforcesImmutableBoundaries() throws {
        let minimum = try WidgetPage(index: 0, size: 1)
        let maximum = try WidgetPage(
            index: WidgetPage.maximumPageIndex,
            size: WidgetPage.maximumPageSize
        )
        XCTAssertEqual(minimum, try WidgetPage(index: 0, size: 1))
        XCTAssertEqual(minimum.size, 1)
        XCTAssertEqual(maximum.index, WidgetPage.maximumPageIndex)
        XCTAssertEqual(maximum.size, WidgetPage.maximumPageSize)

        for invalid in [Int.min, -1, WidgetPage.maximumPageIndex + 1, Int.max] {
            XCTAssertThrowsError(try WidgetPage(index: invalid, size: 1)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        for invalid in [Int.min, -1, 0, WidgetPage.maximumPageSize + 1, Int.max] {
            XCTAssertThrowsError(try WidgetPage(index: 0, size: invalid)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
    }

    func testSET134DoesNotReusePaginationStateAfterProjectionRevisionChanges() throws {
        let fixture = try M16Fixture()
        let configuration = M16WidgetConfiguration()
        let oldProjection = try fixture.projection(revision: 21, applications: [])
        let currentProjection = try fixture.projection(revision: 22, applications: [])
        let oldRoute = try configuration.project(
            from: oldProjection,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .activeApplications,
            instance: fixture.instance
        ).route
        let currentRoute = try configuration.project(
            from: currentProjection,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .activeApplications,
            instance: fixture.instance
        ).route
        let oldState = M16WidgetPaginationState(route: oldRoute, page: try WidgetPage(index: 0, size: 2))

        XCTAssertNotEqual(oldRoute, currentRoute)
        XCTAssertThrowsError(try M16Settings.applyingPagination(
            direction: "down",
            route: oldRoute,
            currentContext: fixture.context,
            projection: currentProjection,
            currentProjectionIdentity: currentProjection.identity,
            at: fixture.now,
            to: oldState
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try M16Settings.applyingPagination(
            direction: "down",
            route: currentRoute,
            currentContext: fixture.context,
            projection: currentProjection,
            currentProjectionIdentity: currentProjection.identity,
            at: fixture.now,
            to: oldState
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testM16DiagnosticsRedactSelectionAndPresentationSentinels() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 12, applications: [fixture.application])
        let configuration = M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID,
            numericWidgetID: 1
        )
        let owner = try configuration.project(
            from: source,
            currentContext: fixture.context,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )
        let state = M16WidgetPaginationState(
            route: owner.route,
            page: try WidgetPage(index: 0, size: 1)
        )
        let rendered = [
            String(describing: configuration), String(reflecting: configuration),
            String(describing: owner), String(reflecting: owner),
            String(describing: owner.applicationSelection), String(reflecting: owner.applicationSelection),
            String(describing: state), String(reflecting: state),
            String(describing: source), String(reflecting: source)
        ].joined(separator: " ")

        XCTAssertFalse(rendered.contains(M16Fixture.privateBundleSentinel))
        XCTAssertFalse(rendered.contains(M16Fixture.privateDisplaySentinel))
        XCTAssertFalse(rendered.contains(M16Fixture.privateIDSentinel))
    }

    func testM16FailuresRemainTypedAndDoNotIncludePrivateProjectionContent() throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 13, applications: [fixture.application])
        let staleContext = try fixture.context(scopeGeneration: 99)

        XCTAssertThrowsError(try M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        ).project(
            from: source,
            currentContext: staleContext,
            at: fixture.now,
            kind: .appDetail,
            instance: fixture.instance
        )) {
            let failure = $0 as? Failure
            XCTAssertEqual(failure?.code, .staleGeneration)
            let output = String(describing: $0) + String(reflecting: $0)
            XCTAssertFalse(output.contains(M16Fixture.privateBundleSentinel))
            XCTAssertFalse(output.contains(M16Fixture.privateDisplaySentinel))
            XCTAssertFalse(output.contains(M16Fixture.privateIDSentinel))
        }
    }

    func testCancelledM16OwnerProjectionDoesNotDeliverAValue() async throws {
        let fixture = try M16Fixture()
        let source = try fixture.projection(revision: 14, applications: [fixture.application])
        let configuration = M16WidgetConfiguration(
            selectedInstalledApplicationID: fixture.application.installedApplicationID
        )
        let gate = M16CancellationGate()
        let task = Task {
            await gate.suspendUntilReleased()
            return try configuration.project(
                from: source,
                currentContext: fixture.context,
                at: fixture.now,
                kind: .appDetail,
                instance: fixture.instance
            )
        }

        await gate.waitUntilSuspended()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("A cancelled owner projection must not be delivered.")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    private func requireSendable<T: Sendable>(_ type: T.Type) {
        _ = type
    }

    private func applyPagination(
        _ direction: String,
        projection: WidgetProjection,
        route: M16WidgetInstanceRoute? = nil,
        to state: M16WidgetPaginationState
    ) throws -> M16WidgetPaginationState {
        let currentRoute = route ?? state.route
        return try M16Settings.applyingPagination(
            direction: direction,
            route: currentRoute,
            currentContext: projection.context,
            projection: projection,
            currentProjectionIdentity: projection.identity,
            at: M16Fixture.instant,
            to: state
        )
    }
}

private struct M16Fixture {
    static let privateBundleSentinel = "private.bundle.sentinel.132"
    static let privateDisplaySentinel = "private display sentinel 133"
    static let privateIDSentinel = "d39e633e-87ee-4f0a-8a52-2b6ed9e1fbed"
    static let instant = Date(timeIntervalSince1970: 1_800_000_100)

    let installationID = InstallationID(rawValue: uuid(1))
    let accountID = AccountID(rawValue: uuid(2))
    let deviceID = DeviceID(rawValue: uuid(3))
    let instance = WidgetInstanceIdentity(rawValue: uuid(4))
    let now = Self.instant
    let scope: Scope
    let context: WidgetProjectionContext
    let application: WidgetApplicationSnapshot

    init() throws {
        scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            deviceID: deviceID
        )
        context = try WidgetProjectionContext(
            scope: scope,
            scopeGeneration: ScopeGeneration(rawValue: 5),
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 7),
                device: DeviceGeneration(rawValue: 11)
            )
        )
        application = try WidgetApplicationSnapshot(
            installedApplicationID: InstalledAppID(rawValue: Self.privateID()),
            key: InstalledApplicationKey(
                deviceID: deviceID,
                effectiveBundleID: EffectiveBundleID(rawValue: Self.privateBundleSentinel)
            ),
            revision: InstalledApplicationRevision(rawValue: 17),
            displayName: WidgetPresentationText(Self.privateDisplaySentinel),
            activity: .active,
            updateStatus: .unknown
        )
    }

    func context(scopeGeneration: UInt64) throws -> WidgetProjectionContext {
        try WidgetProjectionContext(
            scope: scope,
            scopeGeneration: ScopeGeneration(rawValue: scopeGeneration),
            generations: context.generations
        )
    }

    func projection(
        revision: UInt64,
        applications: [WidgetApplicationSnapshot],
        condition: WidgetProjectionCondition = .current,
        generatedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        expiresAt: Date = Date(timeIntervalSince1970: 1_800_000_600)
    ) throws -> WidgetProjection {
        try WidgetProjection(
            identity: WidgetProjectionIdentity(
                revision: ProjectionRevision(rawValue: revision),
                schemaVersion: WidgetProjection.currentSchemaVersion
            ),
            context: context,
            generatedAt: generatedAt,
            expiresAt: expiresAt,
            condition: condition,
            applications: applications,
            operations: [],
            refresh: WidgetRefreshSummary(schedulingState: .notScheduled),
            supportedActions: []
        )
    }

    func applications(count: Int) throws -> [WidgetApplicationSnapshot] {
        try (0..<count).map { index in
            let number = UInt64(index)
            return try WidgetApplicationSnapshot(
                installedApplicationID: InstalledAppID(rawValue: Self.uuid(1_000 + number)),
                key: InstalledApplicationKey(
                    deviceID: deviceID,
                    effectiveBundleID: EffectiveBundleID(rawValue: "com.example.pagination.\(index)")
                ),
                revision: InstalledApplicationRevision(rawValue: number + 1),
                displayName: WidgetPresentationText("Pagination app \(index)"),
                activity: .active,
                updateStatus: .unknown
            )
        }
    }

    func route(
        kind: WidgetKind,
        projection source: WidgetProjection? = nil,
        instance: WidgetInstanceIdentity? = nil,
        revision: UInt64 = 1
    ) throws -> M16WidgetInstanceRoute {
        let resolvedSource = try source ?? projection(revision: revision, applications: [])
        return try M16WidgetConfiguration().project(
            from: resolvedSource,
            currentContext: context,
            at: now,
            kind: kind,
            instance: instance ?? self.instance
        ).route
    }

    static func uuid(_ value: UInt64) -> UUID {
        let text = String(format: "00000000-0000-4000-8000-%012llx", value)
        return UUID(uuidString: text) ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    }

    static func privateID() -> UUID {
        UUID(uuidString: privateIDSentinel) ?? uuid(8)
    }
}

private actor M16CancellationGate {
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var arrivalContinuation: CheckedContinuation<Void, Never>?
    private var hasArrived = false

    func suspendUntilReleased() async {
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
            hasArrived = true
            arrivalContinuation?.resume()
            arrivalContinuation = nil
        }
    }

    func waitUntilSuspended() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { continuation in
            arrivalContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
