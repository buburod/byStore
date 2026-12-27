@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0003Tests: XCTestCase {
    func testCompatibleStableBuildOutsideDisplayLimitIsFrozen() async throws {
        let fixture = try SelectionFixture()
        let newer = try fixture.release("3.0.0", order: 0, minimumOS: "17.0")
        let smallBuild = try fixture.release("2.0.0", build: "2", order: 1)
        let largeBuild = try fixture.release("2.0.0", build: "10", order: 2)
        let nightly = try fixture.release("5.0.0-nightly", track: "nightly", order: 3)
        let obsolete = try fixture.release("6.0.0", order: 4, maximumOS: "14.9")
        let candidates = [obsolete, nightly, largeBuild, newer, smallBuild]
        let selection = try await fixture.prepare(candidates, limit: 1)
        XCTAssertEqual(selection.compatibleReleases, [smallBuild, largeBuild])
        XCTAssertEqual(selection.proposedRelease, largeBuild)
        XCTAssertNil(selection.reviewReason)
        XCTAssertEqual(selection.configuration.globalRevision, .init(rawValue: 3))
        XCTAssertEqual(selection.configuration.sourceRevision, .init(rawValue: 7))
        let exact = try await selection.freeze(.recommended, clock: fixture.clock) { id, target in
            XCTAssertEqual(id, largeBuild.id)
            XCTAssertEqual(target, selection.target)
            return try largeBuild.select(for: target, at: fixture.clock.now())
        }
        XCTAssertEqual(exact, try largeBuild.select(for: selection.target, at: fixture.clock.now()))
        let readOrder = try await fixture.prepare(candidates.reversed(), limit: 1, target: selection.target)
        XCTAssertEqual(readOrder, selection)
        XCTAssertEqual(String(reflecting: selection), "SourceReleaseSelection(<redacted>)")

        await assertFailure(.unavailable, fixture) {
            _ = try await fixture.prepare([newer, obsolete])
        }
        await assertFailure(.staleGeneration, fixture) {
            _ = try await selection.freeze(.reviewed(newer.id), clock: fixture.clock, using: fixture.unexpectedWrite)
        }
    }

    func testBetaFollowsConfiguredTrackAndDoesNotSupplantNewerCompatibleStable() async throws {
        let fixture = try SelectionFixture()
        let stable = try fixture.release("2.0.0", order: 0)
        let olderNightly = try fixture.release("2.0.0-nightly.9", track: "nightly", order: 1)
        let compatibleAlpha = try fixture.release("3.0.0-alpha", track: "alpha", order: 2)
        let incompatibleNightly = try fixture.release("9.0.0", track: "nightly", order: 3, minimumOS: "17.0")
        let future = try fixture.release("10.0.0", track: "future-track", order: 4)
        let input = [incompatibleNightly, compatibleAlpha, olderNightly, future, stable]

        let nightlySettings = try await fixture.configuration(globalBeta: true)
        let ordinary = try await fixture.prepare(input, settings: nightlySettings)
        XCTAssertEqual(ordinary.proposedRelease, stable)
        XCTAssertEqual(ordinary.compatibleReleases, [stable, olderNightly])
        XCTAssertNil(ordinary.reviewReason)

        let alpha = try await fixture.configuration(globalBeta: true, sourceTrack: "alpha")
        let optedIn = try await fixture.prepare(input, settings: alpha)
        XCTAssertEqual(optedIn.proposedRelease, compatibleAlpha)
        XCTAssertEqual(optedIn.compatibleReleases, [stable, compatibleAlpha])
        XCTAssertNil(optedIn.reviewReason)

        let disabled = try await fixture.configuration(globalBeta: true, sourceBeta: false, sourceTrack: "alpha")
        let optedOut = try await fixture.prepare(input, settings: disabled)
        XCTAssertEqual(optedOut.proposedRelease, stable)
        XCTAssertEqual(optedOut.compatibleReleases, [stable])
        XCTAssertEqual(optedIn.proposedRelease, compatibleAlpha)

        let betaOnly = try await fixture.prepare([olderNightly, incompatibleNightly], settings: nightlySettings)
        XCTAssertEqual(betaOnly.reviewReason, .explicitTrack)
        let explicit = try await fixture.prepare([olderNightly], settings: nightlySettings, channel: "nightly")
        XCTAssertEqual(explicit.proposedRelease, olderNightly)
        XCTAssertEqual(explicit.reviewReason, .explicitTrack)
        await assertFailure(.userRejected, fixture) {
            _ = try await explicit.freeze(.recommended, clock: fixture.clock, using: fixture.unexpectedWrite)
        }
        let reviewed = try await explicit.freeze(.reviewed(olderNightly.id), clock: fixture.clock) { id, target in
            XCTAssertEqual(id, olderNightly.id)
            return try olderNightly.select(for: target, at: fixture.clock.now())
        }
        XCTAssertEqual(reviewed.releaseID, olderNightly.id)
        await assertFailure(.unavailable, fixture) {
            _ = try await fixture.prepare([compatibleAlpha], settings: nightlySettings, channel: "alpha")
        }

        let unknown = try await fixture.configuration(globalBeta: true, sourceTrack: "future-track")
        let inert = try await fixture.prepare(input, settings: unknown)
        XCTAssertEqual(inert.compatibleReleases, [stable])
        XCTAssertEqual(inert.proposedRelease, stable)
        XCTAssertEqual(inert.configuration.betaUpdatesTrack, "future-track")
        XCTAssertEqual(inert.reviewReason, .unsupportedConfiguredTrack)
    }

    func testEqualSemanticBetaUsesItsOwnBuildOrderingAgainstStable() async throws {
        let fixture = try SelectionFixture()
        let stable = try fixture.release("4.1.0", build: "99", order: 0)
        let earlyBeta = try fixture.release("4.1.0", build: "1", track: "nightly", order: 1)
        let newerBeta = try fixture.release("4.1.0", build: "12", track: "nightly", order: 2)
        let settings = try await fixture.configuration(globalBeta: true)
        let selection = try await fixture.prepare([earlyBeta, stable, newerBeta], settings: settings)
        XCTAssertEqual(selection.compatibleReleases, [stable, earlyBeta, newerBeta])
        XCTAssertEqual(selection.proposedRelease, newerBeta)
        XCTAssertNil(selection.reviewReason)
    }

    func testSemanticVersionOrdersWideUnsignedAndSignedLookingPrereleases() async throws {
        let fixture = try SelectionFixture()
        let comparisons: [(String, String)] = [
            ("1.0.0-rc.2", "1.0.0-rc.10"),
            ("1.0.0-rc.10", "v1.0.0"),
            ("1.0.0-2", "1.0.0--1"),
            ("1.0.0-9999999999999999999", "1.0.0-10000000000000000000"),
            ("9999999999999999999.1.1", "10000000000000000000.0.0")
        ]
        for (lower, higher) in comparisons {
            let first = try fixture.release(lower, order: 0)
            let second = try fixture.release(higher, order: 1)
            let selection = try await fixture.prepare([first, second])
            XCTAssertEqual(selection.proposedRelease, second, "\(lower) < \(higher)")
            XCTAssertNil(selection.reviewReason)
        }
    }

    func testHistoricalLabelsUseCompatibleSameTrackPublicationThenFeedOrder() async throws {
        let fixture = try SelectionFixture()
        let original = try fixture.release("private-release-early", order: 0, date: 1)
        let proposed = try fixture.release("private-release-current", order: 1, date: 2)
        let peer = try fixture.release("historical", order: 2, date: 2)
        let incompatible = try fixture.release("last", order: 3, minimumOS: "16.0", date: 3)
        let unconfigured = try fixture.release("beta-label", track: "alpha", order: 4, date: 5)
        let selection = try await fixture.prepare([unconfigured, incompatible, peer, proposed, original])
        XCTAssertEqual(selection.compatibleReleases, [original, proposed, peer])
        XCTAssertEqual(selection.proposedRelease, proposed)
        XCTAssertEqual(selection.reviewReason, .historicalVersion)
        await assertFailure(.userRejected, fixture) {
            _ = try await selection.freeze(.recommended, clock: fixture.clock, using: fixture.unexpectedWrite)
        }
    }

    func testAbsentOpaqueAndEqualBuildPrecedenceRequireReview() async throws {
        let fixture = try SelectionFixture()
        let omitted = try fixture.release("1.0.0", order: 0)
        let literal = try fixture.release("1.0.0", build: "nil", order: 1)
        let buildA = try fixture.release("1.0.0+buildA", build: "01.2", order: 2)
        let buildB = try fixture.release("1.0.0+buildB", build: "1.02", order: 3)
        for group in [[omitted, literal], [buildA, buildB]] {
            let selection = try await fixture.prepare(group.reversed())
            XCTAssertEqual(selection.compatibleReleases, group)
            XCTAssertEqual(selection.proposedRelease, group[0])
            XCTAssertEqual(selection.reviewReason, .ambiguousPrecedence)
            let other = group[1]
            let reviewed = try await selection.freeze(.reviewed(other.id), clock: fixture.clock) { id, target in
                XCTAssertEqual(id, other.id)
                return try other.select(for: target, at: fixture.clock.now())
            }
            XCTAssertEqual(reviewed.releaseID, other.id)
        }
    }

    func testDowngradeAndForeignOrDuplicateHistoryRequireExactReview() async throws {
        let fixture = try SelectionFixture()
        let foreign = try SelectionFixture()
        let installed = try fixture.release("2.0.0", order: 0)
        let fallback = try fixture.release("1.5.0", order: 1)
        let selection = try await fixture.prepare([fallback], installed: installed)
        XCTAssertEqual(selection.reviewReason, .downgrade)
        await assertFailure(.userRejected, fixture) {
            _ = try await selection.freeze(.recommended, clock: fixture.clock, using: fixture.unexpectedWrite)
        }
        await assertFailure(.integrityFailure, fixture) {
            _ = try await fixture.prepare([fallback, fallback])
        }
        let unrelated = try foreign.release("1.5.0", order: 1)
        await assertFailure(.staleGeneration, fixture) {
            _ = try await fixture.prepare([fallback, unrelated])
        }
        await assertFailure(.staleGeneration, fixture) {
            _ = try await fixture.prepare([fallback], installed: unrelated)
        }
        let wrongTarget = try fixture.target(try fixture.query(os: "16.0"))
        await assertFailure(.staleGeneration, fixture) {
            _ = try await SourceReleaseSelection.prepare(fixture.query(), application: fixture.application,
                configuration: selection.configuration, target: wrongTarget, clock: fixture.clock, readHistory: { _ in
                    XCTFail("Mismatched target reached history")
                    return [fallback]
                })
        }
        let unrelatedSettings = try await foreign.configuration()
        await assertFailure(.staleGeneration, fixture) {
            _ = try await fixture.prepare([fallback], settings: unrelatedSettings)
        }
    }

    func testCancellationAndExpiryStopAtReadAndRecordedSelectionBoundaries() async throws {
        let fixture = try SelectionFixture()
        let release = try fixture.release("1.0.0", order: 0)
        let selection = try await fixture.prepare([release])
        let configuration = try await fixture.configuration()
        let query = try fixture.query(target: selection.target)

        let cancelled = Task {
            try await SourceReleaseSelection.prepare(query, application: fixture.application, configuration: configuration,
                target: selection.target, clock: fixture.clock) { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return [release]
                }
        }
        await assertFailure(.cancelled, fixture) { _ = try await cancelled.value }
        let expired = ReleaseSelectionClock()
        await assertFailure(.deadlineExceeded, fixture) {
            _ = try await SourceReleaseSelection.prepare(query, application: fixture.application, configuration: configuration,
                target: selection.target, clock: expired) { _ in
                    expired.expire(at: query.context.deadline.instant)
                    return [release]
                }
        }

        let beforeWrite = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await selection.freeze(.recommended, clock: fixture.clock, using: fixture.unexpectedWrite)
        }
        await assertFailure(.cancelled, fixture) { _ = try await beforeWrite.value }

        let afterWrite = Task {
            try await selection.freeze(.recommended, clock: fixture.clock) { _, target in
                let committed = try release.select(for: target, at: fixture.clock.now())
                withUnsafeCurrentTask { $0?.cancel() }
                return committed
            }
        }
        await assertFailure(.cancelled, fixture, certainty: .confirmed) { _ = try await afterWrite.value }

        let writeClock = ReleaseSelectionClock()
        await assertFailure(.deadlineExceeded, fixture, certainty: .confirmed) {
            _ = try await selection.freeze(.recommended, clock: writeClock) { _, target in
                let committed = try release.select(for: target, at: writeClock.now())
                writeClock.expire(at: target.context.deadline.instant)
                return committed
            }
        }
    }

    func testStorageAndUncertainWriterResponsesRetainTypedRecoveryAndRedact() async throws {
        let fixture = try SelectionFixture()
        let release = try fixture.release("1.0.0", order: 0)
        let selection = try await fixture.prepare([release])
        let query = try fixture.query(target: selection.target)
        await assertFailure(.persistenceFailure, fixture) {
            _ = try await SourceReleaseSelection.prepare(query, application: fixture.application,
                configuration: selection.configuration, target: selection.target, clock: fixture.clock) { _ in
                    throw ReleaseSelectionFixtureError.fixture("private-release-secret")
                }
        }
        await assertFailure(.unknownOutcome, fixture, certainty: .unknown) {
            _ = try await selection.freeze(.recommended, clock: fixture.clock) { _, _ in
                throw ReleaseSelectionFixtureError.fixture("private-release-ambiguous-write")
            }
        }
        let different = try fixture.release("2.0.0", order: 1)
        await assertFailure(.unknownOutcome, fixture, certainty: .unknown) {
            _ = try await selection.freeze(.recommended, clock: fixture.clock) { _, target in
                try different.select(for: target, at: fixture.clock.now())
            }
        }
    }

    func testScopedSelectionCommitsThroughM17AndReopensWithoutAcquisitionAuthority() async throws {
        let fixture = try SelectionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try await fixture.open()
        let source = try await fixture.admit(in: first.repository, trust: .metadataAndReleaseSelection)
        let query = try fixture.query(source: source)
        let application = try await first.repository.application(query.sourceApplication, context: query.context)
        let configuration = try await fixture.configuration()
        let selection = try await SourceReleaseSelection.prepare(query, application: XCTUnwrap(application),
            configuration: configuration, target: fixture.target(query), clock: fixture.clock,
            readHistory: { try await first.repository.releaseHistory($0) })
        XCTAssertEqual(selection.proposedRelease.key.version.rawValue, "2.0.0")
        let committed = try await selection.freeze(.recommended, clock: fixture.clock) { id, target in
            try await first.repository.select(id, target: target,
                expected: first.repository.revision(deadline: fixture.deadline), batchID: UUID())
        }
        XCTAssertEqual(committed, try selection.proposedRelease.select(for: selection.target, at: fixture.clock.now()))

        let failedTarget = try fixture.target(fixture.query(source: source))
        let missing = try await SourceReleaseSelection.prepare(fixture.query(target: failedTarget),
            application: XCTUnwrap(application), configuration: configuration, target: failedTarget,
            clock: fixture.clock, readHistory: { try await first.repository.releaseHistory($0) })
        await first.store.armFaultForTesting(.unknownBeforeSave)
        await assertFailure(.unknownOutcome, fixture, certainty: .unknown) {
            _ = try await missing.freeze(.recommended, clock: fixture.clock) { id, target in
                try await first.repository.select(id, target: target,
                    expected: first.repository.revision(deadline: fixture.deadline), batchID: UUID())
            }
        }
        try await first.store.close()

        let reopened = try await fixture.open()
        let history = try await reopened.repository.historicalSelection(operation: query.context.operation,
            deadline: fixture.deadline)
        let unconfirmed = try await reopened.repository.historicalSelection(operation: failedTarget.context.operation,
            deadline: fixture.deadline)
        XCTAssertEqual(history, selection.proposedRelease)
        XCTAssertNil(unconfirmed)
        try await reopened.store.close()
    }

    func testCancellationAfterRealStoreCommitRetainsExactSelectionForRecovery() async throws {
        let fixture = try SelectionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try await fixture.open()
        let source = try await fixture.admit(in: first.repository, trust: .metadataAndReleaseSelection)
        let query = try fixture.query(source: source)
        let application = try await first.repository.application(query.sourceApplication, context: query.context)
        let configuration = try await fixture.configuration()
        let selection = try await SourceReleaseSelection.prepare(query, application: XCTUnwrap(application),
            configuration: configuration, target: fixture.target(query), clock: fixture.clock,
            readHistory: { try await first.repository.releaseHistory($0) })
        let generationProbe = try PostCommitSelectionFence(store: first.store,
            installation: Scope(installationID: fixture.installation), operation: query.context.operation)
        let guarded = try fixture.repository(for: first.store, generations: generationProbe)
        let cancelled = Task {
            try await selection.freeze(.recommended, clock: fixture.clock) { id, target in
                try await guarded.select(id, target: target,
                    expected: guarded.revision(deadline: fixture.deadline), batchID: UUID())
            }
        }
        await assertFailure(.cancelled, fixture, certainty: .confirmed) { _ = try await cancelled.value }
        try await first.store.close()

        let reopened = try await fixture.open()
        let historical = try await reopened.repository.historicalSelection(operation: query.context.operation,
            deadline: fixture.deadline)
        XCTAssertEqual(historical, selection.proposedRelease)
        try await reopened.store.close()
    }

    private func assertFailure(_ expected: FailureCode, _ fixture: SelectionFixture, certainty: EffectCertainty? = nil,
                               file: StaticString = #filePath, line: UInt = #line,
                               _ perform: () async throws -> Void) async {
        do {
            try await perform()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, expected, file: file, line: line)
            if let certainty {
                XCTAssertEqual(failure?.classification.effectCertainty, certainty, file: file, line: line)
                XCTAssertEqual(failure?.classification.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            for privateText in ["private-release", fixture.installation.rawValue.uuidString, fixture.sourceID.rawValue.uuidString] {
                XCTAssertFalse(String(describing: error).contains(privateText), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(privateText), file: file, line: line)
            }
        }
    }
}

private struct SelectionFixture: Sendable {
    let sourceID = SourceID(UUID())
    let installation = InstallationID(UUID())
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
    let clock = ReleaseSelectionClock()
    let application: SourceApplication
    let root: URL
    let schema: StoreSchema

    init() throws {
        let key = SourceApplicationKey(sourceID: sourceID, originalBundleID: .init("org.example.private-release"))
        let revision = try CatalogRevision(sourceID: sourceID, revision: 1, sourceGeneration: .init(rawValue: 1),
            corpusDigest: .init(bytes: Data(repeating: 19, count: 32)))
        application = try SourceApplication(id: .init(UUID()), key: key, revision: revision,
            name: CatalogText("private-release name"))
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let backing = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = backing.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0003-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion, minimumReadableVersion: 1)
    }

    func context(_ scope: Scope) -> CatalogRequestContext {
        .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope, generations: .init(), sourceGeneration: .init(rawValue: 1), deadline: deadline)
    }

    func query(channel: String? = nil, limit: UInt16 = ReleaseQuery.maximumResults, os: String = "15.0",
               source: CatalogSourceRecord? = nil, target: TargetCompatibility? = nil) throws -> ReleaseQuery {
        let key = target?.sourceApplication ?? source?.applications.first ?? application.key
        let scope = try Scope(installationID: installation, appID: .catalog(key), sourceID: key.sourceID)
        let current = try source.map { try XCTUnwrap($0.lastGood) } ?? application.revision
        return try ReleaseQuery(sourceApplication: key, channel: channel.map { .init($0) },
            targetOS: target?.operatingSystem ?? CatalogOSVersion(os), platform: .init("ios"),
            catalogRevision: target?.catalogRevision ?? current, context: target?.context ?? context(scope), limit: limit)
    }

    func target(_ query: ReleaseQuery) throws -> TargetCompatibility {
        try .init(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS, platform: query.platform,
            catalogRevision: query.catalogRevision, context: query.context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: query.catalogRevision.corpusDigest)))
    }

    func release(_ version: String, build: String? = nil, track: String = "stable", order: UInt32,
                 minimumOS: String? = nil, maximumOS: String? = nil, date: TimeInterval? = nil) throws -> ReleaseDescriptor {
        try .init(id: .init(UUID()), sourceAppID: application.id, sourceApplication: application.key,
            track: .init(track), version: .init(version), build: build.map { .init($0) }, platform: .init("ios"),
            descriptorDigest: .init(digest: application.revision.corpusDigest), catalogRevision: application.revision,
            artifactURL: XCTUnwrap(URL(string: "https://assets.example/private-release.ipa")),
            contentDigest: nil, expectedByteCount: 12, operatingSystems: .init(
                minimum: minimumOS.map { try CatalogOSVersion($0) }, maximum: maximumOS.map { try CatalogOSVersion($0) }),
            feedOrder: order, publishedAt: date.map(Date.init(timeIntervalSince1970:)))
    }

    func prepare(_ releases: [ReleaseDescriptor], settings: M09ResolvedSourceConfiguration? = nil,
                 channel: String? = nil, limit: UInt16 = ReleaseQuery.maximumResults, installed: ReleaseDescriptor? = nil,
                 target explicitTarget: TargetCompatibility? = nil) async throws -> SourceReleaseSelection {
        let query = try query(channel: channel, limit: limit, target: explicitTarget)
        let options: M09ResolvedSourceConfiguration
        if let settings { options = settings } else { options = try await configuration() }
        return try await SourceReleaseSelection.prepare(query, application: application,
            configuration: options, target: explicitTarget ?? target(query), installedRelease: installed,
            clock: clock, readHistory: { _ in releases })
    }

    func unexpectedWrite(_: ReleaseID, _: TargetCompatibility) async throws -> AcquisitionSpec {
        XCTFail("Rejected release reached the owner writer")
        throw ReleaseSelectionFixtureError.fixture("private-release unexpected dispatch")
    }

    func configuration(globalBeta: Bool = false, sourceBeta: Bool? = nil, sourceTrack: String? = nil) async throws -> M09ResolvedSourceConfiguration {
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: sourceID))
        let globalRevision = ConfigurationRevision(rawValue: 3)
        let sourceRevision = ConfigurationRevision(rawValue: 7)
        func setting(_ rawID: String, _ value: SettingValue, _ scope: SettingScope) throws -> ConfigurationSetting {
            try .init(identity: .init(id: SettingID(rawID), scope: scope), value: value, businessOwner: .sourcesAndCatalog)
        }
        let global = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: globalRevision), scope: globalScope, settings: [setting(M09Settings.set038, .init(boolean: globalBeta), globalScope)])
        var overrides: [ConfigurationSetting] = []
        if let sourceBeta { overrides.append(try setting(M09Settings.set038, .init(boolean: sourceBeta), sourceScope)) }
        if let sourceTrack { overrides.append(try setting(M09Settings.set079, .init(string: sourceTrack), sourceScope)) }
        let source = try ConfigSnapshot(id: .init(scope: sourceScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: sourceRevision), scope: sourceScope, settings: overrides)
        let port = SelectionConfiguration(snapshots: [globalScope: global, sourceScope: source],
            schema: try M09Settings.configurationSchema())
        let globalOptions = try await M09Settings.loadGlobalConfiguration(from: port, expectedScope: globalScope,
            expectedRevision: globalRevision)
        let sourceOptions = try await M09Settings.loadSourceOverrides(from: port, expectedScope: sourceScope,
            expectedRevision: sourceRevision)
        return try .init(global: globalOptions, source: sourceOptions)
    }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw ReleaseSelectionFixtureError.fixture("fixture store") }
        return (store, try repository(for: store))
    }

    func repository(for store: PrivateStore, generations: (any ConfigurationGenerationFence)? = nil) throws -> CatalogRepository {
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: SelectionFileAccess(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts,
            clock: clock, generations: generations)
    }

    func admit(in repository: CatalogRepository, trust: SourceTrustChoice) async throws -> CatalogSourceRecord {
        let input = try SourceInput(url: XCTUnwrap(URL(string: "https://catalog.example/private-release")),
            context: context(Scope(installationID: installation)))
        let data = Data("""
            {"name":"Fixture","apps":[{"name":"App","bundleIdentifier":"org.example.private-release",
              "developerName":"Fixture development","localizedDescription":"Example","iconURL":"https://assets.example/icon.png",
              "versions":[{"version":"3.0.0","date":"2025-01-03","size":12,"downloadURL":"https://assets.example/New.ipa","minOSVersion":"17.0"},
                          {"version":"2.0.0","date":"2025-01-01","size":8,"downloadURL":"https://assets.example/Fallback.ipa"}]}]}
            """.utf8)
        let workflow = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in SourceFeedResponse(data: data, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let proposal = try await workflow.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0), sourceID: sourceID)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: trust,
            context: input.context, expiresAt: deadline)
        let result = try await workflow.add(proposal, consent: consent, batchID: UUID())
        XCTAssertEqual(result.admittedSourceID, sourceID)
        let recorded = try await repository.source(sourceID, deadline: deadline)
        return try XCTUnwrap(recorded)
    }
}

/// Interrupts only after the actual M17 selection row can be read under its owning scope.
private struct PostCommitSelectionFence: ConfigurationGenerationFence {
    let store: PrivateStore
    let installation: Scope
    let operation: OperationIdentity

    func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        let historical = try await store.readHistorical(owner: .catalog,
            key: .catalogOwner(installation.installationID, .selected(operation)), scope: installation, generations: .init())
        if historical != nil {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return .init()
    }

    func withExclusiveMutation(scope: Scope, expected: ContextGenerations, operation: OperationIdentity,
        deadline: MonotonicDeadline, body: @escaping @Sendable () async throws -> CommitReceipt) async throws -> CommitReceipt {
        XCTFail("Selection fixture used the generation read seam only")
        throw ReleaseSelectionFixtureError.fixture("private-release unexpected fence")
    }
}

private final class ReleaseSelectionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire(at deadline: MonotonicInstant) { lock.withLock { instant = deadline } }
}

private struct SelectionConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope], schema.validateSnapshot(snapshot).isEmpty else {
            throw ReleaseSelectionFixtureError.fixture("configuration fixture")
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw ReleaseSelectionFixtureError.fixture("read-only configuration fixture")
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        throw ReleaseSelectionFixtureError.fixture("read-only configuration fixture")
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw ReleaseSelectionFixtureError.fixture("read-only configuration fixture")
    }
}

private struct SelectionFileAccess: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw ReleaseSelectionFixtureError.fixture("fixture file")
    }
}

private enum ReleaseSelectionFixtureError: Error { case fixture(String) }
