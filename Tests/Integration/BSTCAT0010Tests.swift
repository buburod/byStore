@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0010Tests: XCTestCase {
    func testReopenedHistoryPreservesFeedOrderDatesNotesAndBuildPresence() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let record = try await fixture.add(first.repository)
        try await first.store.close()

        let reopened = try await fixture.open()
        let query = try fixture.query(record)
        let timeline = try await fixture.load(query, repository: reopened.repository)
        XCTAssertEqual(timeline.releases.map(\.key.version.rawValue), ["3.0.0", "3.0.0", "1.0.0", "2.0.0", "4.0.0-nightly", "5.0.0-preview"])
        XCTAssertEqual(timeline.releases.map(\.feedOrder), [0, 1, 2, 3, 4, 5])
        let firstRelease = try XCTUnwrap(timeline.releases.first)
        let alternate = timeline.releases[1]
        XCTAssertNil(firstRelease.key.build)
        XCTAssertEqual(alternate.key.build?.rawValue, "nil")
        XCTAssertNotEqual(firstRelease.key, alternate.key)
        XCTAssertEqual(firstRelease.notes?.value, VersionFixture.hostileNotes)
        XCTAssertEqual(alternate.notes?.value, "Explicit build marker in this feed.")
        XCTAssertNil(timeline.releases[2].notes)
        XCTAssertEqual(firstRelease.publishedAt?.timeIntervalSince1970, 1_735_862_400)
        XCTAssertEqual(firstRelease.operatingSystems.minimum, try CatalogOSVersion("17.0"))
        XCTAssertEqual(alternate.operatingSystems.maximum, try CatalogOSVersion("14.0"))
        XCTAssertFalse(String(describing: firstRelease).contains("private-version"))
        XCTAssertFalse(String(reflecting: timeline).contains("private-version"))
        XCTAssertEqual(timeline.tracks.map(\.channel.rawValue), ["stable", "nightly", "future-track"])
        try await reopened.store.close()
    }

    func testFallbackFollowsFeedOrderEvenWhenOutsideTheDisplayLimit() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record, channel: "stable", limit: 1)
        let before = try await process.repository.revision(deadline: fixture.deadline)
        let timeline = try await fixture.load(query, repository: process.repository)
        XCTAssertEqual(timeline.releases.map(\.key.version.rawValue), ["3.0.0"])
        let stable = try XCTUnwrap(timeline.stableTrack)
        XCTAssertEqual(stable.latestAvailable, timeline.releases.first)
        XCTAssertEqual(stable.latestCompatible?.key.version.rawValue, "1.0.0")
        XCTAssertEqual(stable.compatibleFallback, stable.latestCompatible)
        let priorPort = try await process.repository.releases(query)
        XCTAssertEqual(priorPort.map(\.key.version.rawValue), ["1.0.0"])
        XCTAssertEqual(priorPort.first, stable.compatibleFallback)
        let nextOS = try await fixture.load(fixture.query(record, channel: "stable", os: "17.0"), repository: process.repository)
        XCTAssertEqual(nextOS.stableTrack?.latestCompatible, nextOS.stableTrack?.latestAvailable)
        XCTAssertNil(nextOS.stableTrack?.compatibleFallback)
        let unchanged = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(unchanged, before)
        try await process.store.close()
    }

    func testScopeBoundSettingsExposeExactBetaTrackAndInertUnknownMetadata() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record)
        let inherited = try await fixture.configuration(record.id, globalBeta: true, globalTrack: "nightly")
        let enabled = try await fixture.load(query, repository: process.repository, settings: inherited)
        XCTAssertEqual(enabled.configuration.globalRevision, .init(rawValue: 3))
        XCTAssertEqual(enabled.configuration.sourceRevision, .init(rawValue: 7))
        XCTAssertEqual(enabled.configuredBetaTrack?.channel.rawValue, "nightly")
        XCTAssertEqual(enabled.configuredBetaTrack?.latestCompatible?.key.version.rawValue, "4.0.0-nightly")
        XCTAssertEqual(enabled.stableTrack?.latestCompatible?.key.version.rawValue, "1.0.0")
        let disabled = try await fixture.configuration(record.id, globalBeta: true, globalTrack: "nightly", sourceBeta: false)
        let sourceOverride = try await fixture.load(query, repository: process.repository, settings: disabled)
        XCTAssertNil(sourceOverride.configuredBetaTrack)
        XCTAssertEqual(sourceOverride.configuration.betaUpdatesTrack, "nightly")
        XCTAssertEqual(enabled.configuredBetaTrack?.channel.rawValue, "nightly")

        let future = try await fixture.configuration(record.id, globalBeta: true, globalTrack: "nightly", sourceTrack: "future-track")
        let historical = try await fixture.load(query, repository: process.repository, settings: future)
        let unknown = try XCTUnwrap(historical.tracks.first { $0.channel.rawValue == "future-track" })
        XCTAssertFalse(unknown.isRecognizedChannel)
        XCTAssertEqual(unknown.latestAvailable.notes?.value, "Future track text")
        XCTAssertEqual(historical.configuration.betaUpdatesTrack, "future-track")
        XCTAssertNil(historical.configuredBetaTrack)
        XCTAssertNil(unknown.compatibleFallback)
        let explicit = try await fixture.load(fixture.query(record, channel: "nightly"), repository: process.repository,
                                              settings: inherited)
        XCTAssertEqual(explicit.releases.map(\.key.trackID.rawValue), ["nightly"])
        XCTAssertNil(explicit.stableTrack)
        try await process.store.close()
    }

    func testLegacyFlatVersionRetainsNightlyIdentityAndOptionalNotes() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let old = try await fixture.add(process.repository, body: fixture.legacy(
            version: "legacy-build", isBeta: true, notes: "Legacy release text"))
        let noNotes = try await fixture.add(process.repository, address: "https://stable.example/feed",
            body: fixture.legacy(version: "legacy-stable", isBeta: false, notes: nil))
        try await process.store.close()
        let reopened = try await fixture.open()
        let observed = try await fixture.load(fixture.query(old), repository: reopened.repository)
        let first = try XCTUnwrap(observed.releases.first)
        XCTAssertEqual(first.key.trackID.rawValue, "nightly")
        XCTAssertEqual(first.key.version.rawValue, "legacy-build")
        XCTAssertNil(first.key.build)
        XCTAssertEqual(first.notes?.value, "Legacy release text")
        XCTAssertNil(observed.stableTrack)
        XCTAssertNil(observed.configuredBetaTrack)
        let stable = try await fixture.load(fixture.query(noNotes), repository: reopened.repository)
        XCTAssertEqual(stable.releases.first?.key.trackID.rawValue, "stable")
        XCTAssertNil(stable.releases.first?.notes)
        try await reopened.store.close()
    }

    func testNoteRefreshPreservesReleaseIdentityAndEarlierFrozenSelection() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository,
            body: fixture.legacy(version: "1.0.0", isBeta: false, notes: "First note"),
            trust: .metadataAndReleaseSelection)
        let query = try fixture.query(record)
        let initial = try await fixture.load(query, repository: process.repository)
        let release = try XCTUnwrap(initial.releases.first)
        let target = try TargetCompatibility(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS,
            platform: query.platform, catalogRevision: query.catalogRevision, context: query.context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: query.catalogRevision.corpusDigest)))
        let acquisition = try await process.repository.select(release.id, target: target,
            expected: process.repository.revision(deadline: fixture.deadline), batchID: UUID())
        XCTAssertEqual(acquisition.releaseID, release.id)
        let before = try await process.repository.historicalSelection(operation: query.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(before, release)

        let read = try await process.repository.application(query.sourceApplication, context: query.context)
        let app = try XCTUnwrap(read)
        let revision = try CatalogRevision(sourceID: record.id, revision: query.catalogRevision.revision + 1,
            sourceGeneration: query.catalogRevision.sourceGeneration, corpusDigest: .init(bytes: Data(repeating: 91, count: 32)))
        let updatedApp = try SourceApplication(id: app.id, key: app.key, revision: revision,
            name: app.name, developer: app.developer, localizedDescription: app.localizedDescription, icon: app.icon)
        let updatedRelease = try ReleaseDescriptor(id: release.id, sourceAppID: app.id, sourceApplication: app.key,
            track: release.key.trackID, version: release.key.version, build: release.key.build, platform: release.key.platform,
            descriptorDigest: release.key.artifactDescriptorDigest, catalogRevision: revision, artifactURL: release.artifactURL,
            contentDigest: release.contentDigest, expectedByteCount: release.expectedByteCount,
            operatingSystems: release.operatingSystems, feedOrder: release.feedOrder, publishedAt: release.publishedAt,
            notes: CatalogText("Corrected note"))
        let sourceScope = try Scope(installationID: fixture.installation, sourceID: record.id)
        let refresh = try await process.repository.merge(
            CatalogCorpus(revision: revision, schemaDigest: record.schemaDigest, applications: [updatedApp], releases: [updatedRelease]),
            policy: FetchPolicy(context: fixture.context(scope: sourceScope), expectedRevision: record.revision),
            expected: process.repository.revision(deadline: fixture.deadline), batchID: UUID())
        XCTAssertEqual(refresh.disposition, .committed)
        await expect(.staleGeneration) { _ = try await fixture.load(query, repository: process.repository) }
        try await process.store.close()

        let reopened = try await fixture.open()
        let latest = try await reopened.repository.source(record.id, deadline: fixture.deadline)
        let current = try await fixture.load(fixture.query(XCTUnwrap(latest)), repository: reopened.repository)
        XCTAssertEqual(current.releases.first, updatedRelease)
        XCTAssertEqual(current.releases.first?.id, release.id)
        XCTAssertEqual(current.releases.first?.notes?.value, "Corrected note")
        let frozen = try await reopened.repository.historicalSelection(operation: query.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(frozen, release)
        XCTAssertEqual(frozen?.notes?.value, "First note")
        try await reopened.store.close()
    }

    func testForeignStaleAndDuplicateHistoryCannotBecomeTheDisplayedResult() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let one = try await fixture.add(process.repository)
        let two = try await fixture.add(process.repository, address: "https://two.example/feed")
        let query = try fixture.query(one)
        let alternateQuery = try fixture.query(two)
        let apps = try await process.repository.application(query.sourceApplication, context: query.context)
        let app = try XCTUnwrap(apps)
        let foreignApps = try await process.repository.application(alternateQuery.sourceApplication, context: alternateQuery.context)
        let foreign = try XCTUnwrap(foreignApps)
        let settings = try await fixture.configuration(one.id)
        let otherSettings = try await fixture.configuration(two.id)
        let history = try await process.repository.releaseHistory(query)
        let unrelated = try await process.repository.releaseHistory(alternateQuery)
        let never: VersionsAndReleaseNotes.ReadHistory = { _ in
            XCTFail("An unrelated app or configuration reached the history reader")
            return []
        }
        await expect(.staleGeneration) {
            _ = try await VersionsAndReleaseNotes.load(query, application: app, configuration: otherSettings,
                                                       clock: fixture.clock, readHistory: never)
        }
        await expect(.staleGeneration) {
            _ = try await VersionsAndReleaseNotes.load(query, application: foreign, configuration: settings,
                                                       clock: fixture.clock, readHistory: never)
        }
        await expect(.staleGeneration) {
            _ = try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
                                                       clock: fixture.clock, readHistory: { _ in unrelated })
        }
        await expect(.integrityFailure) {
            _ = try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
                                                       clock: fixture.clock, readHistory: { _ in history + history })
        }
        let stableOnly = try fixture.query(one, channel: "stable")
        await expect(.staleGeneration) {
            _ = try await VersionsAndReleaseNotes.load(stableOnly, application: app, configuration: settings,
                                                       clock: fixture.clock, readHistory: { _ in history })
        }
        let forward = try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
            clock: fixture.clock, readHistory: { _ in history })
        let reversed = try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
            clock: fixture.clock, readHistory: { _ in Array(history.reversed()) })
        XCTAssertEqual(reversed, forward)
        try await process.store.close()
    }

    func testCancelledExpiredAndFailedHistoryReadsPreserveTheCommittedCatalog() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record)
        let returned = try await process.repository.application(query.sourceApplication, context: query.context)
        let app = try XCTUnwrap(returned)
        let settings = try await fixture.configuration(record.id)
        let history = try await process.repository.releaseHistory(query)
        let baseline = try await process.repository.revision(deadline: fixture.deadline)
        let expired = try fixture.query(record, deadline: .init(instant: fixture.clock.now()))
        let unread: VersionsAndReleaseNotes.ReadHistory = { _ in
            XCTFail("An expired or cancelled request reached storage")
            return []
        }
        await expect(.deadlineExceeded) {
            _ = try await VersionsAndReleaseNotes.load(expired, application: app, configuration: settings,
                                                       clock: fixture.clock, readHistory: unread)
        }
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
                                                           clock: fixture.clock, readHistory: unread)
        }
        await expect(.cancelled) { _ = try await early.value }
        let late = Task {
            try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
                clock: fixture.clock, readHistory: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return history
                })
        }
        await expect(.cancelled) { _ = try await late.value }
        await expect(.persistenceFailure) {
            _ = try await VersionsAndReleaseNotes.load(query, application: app, configuration: settings,
                clock: fixture.clock, readHistory: { _ in throw VersionFixtureFailure.unavailable("private-version-read-error") })
        }
        let after = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, baseline)
        let stillGood = try await fixture.load(query, repository: process.repository)
        XCTAssertEqual(stillGood.releases, history.sorted(by: ReleaseDescriptor.precedesInFeed))
        try await process.store.close()
    }

    func testMalformedAndOverBoundedReleaseNotesLeaveLastGoodUnchanged() async throws {
        let fixture = try VersionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record)
        let before = try await fixture.load(query, repository: process.repository)
        let baseline = try await process.repository.revision(deadline: fixture.deadline)
        let invalidNotes: [Any] = [String(repeating: "a", count: CatalogText.maximumUTF8Count + 1),
                                   ["private-version": "invalid"]]
        for notes in invalidNotes {
            let bad = try fixture.legacy(version: "1.0.0", isBeta: false, notes: notes)
            await expect(.invalidInput) {
                _ = try await fixture.add(process.repository, address: "https://bad.example/feed", body: bad)
            }
        }
        let after = try await fixture.load(query, repository: process.repository)
        let unchanged = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        XCTAssertEqual(unchanged, baseline)
        try await process.store.close()
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-version"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-version"), file: file, line: line)
        }
    }
}

private struct VersionFixture: Sendable {
    static let hostileNotes = "**Notes** [private-version-link](javascript:alert(1))"
    let root: URL
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let scope: Scope
    let clock = VersionClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0010-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
    }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw VersionFixtureFailure.unavailable("fixture") }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: VersionFixtureFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return (store, try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts, clock: clock))
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(scope: Scope? = nil, deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope ?? self.scope, generations: .init(), sourceGeneration: .init(rawValue: 1),
            deadline: deadline ?? self.deadline)
    }

    func add(_ repository: CatalogRepository, address: String = "https://catalog.example/feed", body: Data? = nil,
             trust: SourceTrustChoice = .metadataOnly) async throws -> CatalogSourceRecord {
        let input = try SourceInput(url: XCTUnwrap(URL(string: address)), context: context())
        let source = body ?? modern()
        let workflow = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in SourceFeedResponse(data: source, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let proposal = try await workflow.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: trust,
            context: input.context, expiresAt: deadline)
        let saved = try await workflow.add(proposal, consent: consent, batchID: UUID())
        let id = try XCTUnwrap(saved.admittedSourceID)
        let record = try await repository.source(id, deadline: deadline)
        return try XCTUnwrap(record)
    }

    func query(_ record: CatalogSourceRecord, channel: String? = nil, os: String = "15.0",
               limit: UInt16 = ReleaseQuery.maximumResults, deadline: MonotonicDeadline? = nil) throws -> ReleaseQuery {
        let key = try XCTUnwrap(record.applications.first)
        let appScope = try Scope(installationID: installation, appID: .catalog(key), sourceID: record.id)
        return try ReleaseQuery(sourceApplication: key, channel: channel.map { try ReleaseTrackID($0) },
            targetOS: CatalogOSVersion(os), platform: .init("ios"), catalogRevision: XCTUnwrap(record.lastGood),
            context: context(scope: appScope, deadline: deadline), limit: limit)
    }

    func configuration(_ sourceID: SourceID, globalBeta: Bool = false, globalTrack: String = "nightly",
                       sourceBeta: Bool? = nil, sourceTrack: String? = nil) async throws -> M09ResolvedSourceConfiguration {
        let globalScope = try SettingScope(identity: scope)
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: sourceID))
        let globalRevision = ConfigurationRevision(rawValue: 3)
        let sourceRevision = ConfigurationRevision(rawValue: 7)
        let globalID = ConfigSnapshotID(scope: globalScope.identity, schemaVersion: SettingSchema.v1Version, revision: globalRevision)
        let sourceSnapshotID = ConfigSnapshotID(scope: sourceScope.identity, schemaVersion: SettingSchema.v1Version, revision: sourceRevision)
        let global = try ConfigSnapshot(id: globalID, scope: globalScope, settings: [
            setting(M09Settings.set038, .init(boolean: globalBeta), scope: globalScope),
            setting(M09Settings.set079, .init(string: globalTrack), scope: globalScope)
        ])
        var overrides: [ConfigurationSetting] = []
        if let sourceBeta {
            overrides.append(try setting(M09Settings.set038, .init(boolean: sourceBeta), scope: sourceScope))
        }
        if let sourceTrack {
            overrides.append(try setting(M09Settings.set079, .init(string: sourceTrack), scope: sourceScope))
        }
        let source = try ConfigSnapshot(id: sourceSnapshotID, scope: sourceScope, settings: overrides)
        let port = VersionConfiguration(snapshots: [globalScope: global, sourceScope: source],
                                        schema: try M09Settings.configurationSchema())
        let globalValues = try await M09Settings.loadGlobalConfiguration(from: port, expectedScope: globalScope,
                                                                        expectedRevision: globalRevision)
        let sourceValues = try await M09Settings.loadSourceOverrides(from: port, expectedScope: sourceScope,
                                                                   expectedRevision: sourceRevision)
        return try M09ResolvedSourceConfiguration(global: globalValues, source: sourceValues)
    }

    private func setting(_ rawID: String, _ value: SettingValue, scope: SettingScope) throws -> ConfigurationSetting {
        try ConfigurationSetting(identity: .init(id: SettingID(rawID), scope: scope), value: value,
                                 businessOwner: .sourcesAndCatalog)
    }

    func load(_ query: ReleaseQuery, repository: CatalogRepository,
              settings: M09ResolvedSourceConfiguration? = nil) async throws -> VersionsAndReleaseNotes {
        let application = try await repository.application(query.sourceApplication, context: query.context)
        let app = try XCTUnwrap(application)
        let current: M09ResolvedSourceConfiguration
        if let settings {
            current = settings
        } else {
            current = try await configuration(query.sourceApplication.sourceID)
        }
        return try await VersionsAndReleaseNotes.load(query, application: app, configuration: current, clock: clock,
                                                       readHistory: { try await repository.releaseHistory($0) })
    }

    func modern() -> Data {
        Data("""
            {"name":"Fixture","apps":[{"name":"App","bundleIdentifier":"org.example.release",
              "developerName":"Fixture development","localizedDescription":"Example","iconURL":"https://assets.example/icon.png",
              "releaseChannels":[
                {"track":"stable","releases":[
                  {"version":"3.0.0","date":"2025-01-03","size":12,"downloadURL":"https://assets.example/New.ipa",
                   "localizedDescription":"\(Self.hostileNotes)","minOSVersion":"17.0"},
                  {"version":"3.0.0","buildVersion":"nil","date":"2025-01-03","size":12,"downloadURL":"https://assets.example/New.ipa",
                   "localizedDescription":"Explicit build marker in this feed.","maxOSVersion":"14.0"},
                  {"version":"1.0.0","date":"2025-01-01","size":8,"downloadURL":"https://assets.example/Original.ipa"},
                  {"version":"2.0.0","date":"2025-01-02","size":10,"downloadURL":"https://assets.example/Other.ipa"}
                ]},
                {"track":"nightly","releases":[{"version":"4.0.0-nightly","date":"2025-01-04","size":7,
                  "downloadURL":"https://assets.example/Nightly.ipa","localizedDescription":"Nightly note"}]},
                {"track":"future-track","releases":[{"version":"5.0.0-preview","date":"2025-01-05","size":11,
                  "downloadURL":"https://assets.example/Future.ipa","localizedDescription":"Future track text"}]}
              ]
            }]}
            """.utf8)
    }

    func legacy(version: String, isBeta: Bool, notes: Any?) throws -> Data {
        var app: [String: Any] = [
            "name": "Legacy app", "developerName": "Fixture", "localizedDescription": "Legacy description",
            "bundleIdentifier": "org.example.release", "iconURL": "https://assets.example/icon.png",
            "version": version, "versionDate": "2025-01-01", "downloadURL": "https://assets.example/Legacy.ipa",
            "size": 9, "beta": isBeta
        ]
        if let notes { app["versionDescription"] = notes }
        return try JSONSerialization.data(withJSONObject: ["name": "Fixture source", "apps": [app]], options: .sortedKeys)
    }
}

private struct VersionConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope], schema.validateSnapshot(snapshot).isEmpty else {
            throw VersionFixtureFailure.unavailable("configuration fixture")
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw VersionFixtureFailure.unavailable("read-only configuration fixture")
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        throw VersionFixtureFailure.unavailable("read-only configuration fixture")
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw VersionFixtureFailure.unavailable("read-only configuration fixture")
    }
}

private struct VersionClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private enum VersionFixtureFailure: Error { case unavailable(String) }

private struct VersionFixtureFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw VersionFixtureFailure.unavailable("fixture file")
    }
}
