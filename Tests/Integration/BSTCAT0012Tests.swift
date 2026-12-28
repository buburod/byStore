import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0012Tests: XCTestCase {
    func testSearchMatchesAllTermsAcrossTheFourCatalogFields() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let match = try fixture.entry(11, name: "Café Studio", developer: "Árvore Software",
            subtitle: "Organize [Pins]", bundle: "example.FieldNotes")
        let onlySomeTerms = try fixture.entry(12, name: "Café Reader", developer: "Árvore Software",
            subtitle: "Organize bookmarks", bundle: "example.Reader", description: "FieldNotes [Pins]")
        let source = try fixture.source([onlySomeTerms, match])
        let result = try fixture.query([source], settings, text: "  cAFe\tÁRVORE\n[pins] fieldnotes café  ")
        XCTAssertEqual(result.entries, [match])
        XCTAssertEqual(try fixture.query([source], settings, text: "café not-present").entries, [])
        XCTAssertEqual(try fixture.query([source], settings, text: ".*").entries, [])
        XCTAssertEqual(try fixture.query([source], settings, text: "FieldNotes").entries, [match])
        XCTAssertEqual(result.context, fixture.context)
    }

    func testEmptyAndWhitespaceQueriesAndExactTextBounds() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let app = try fixture.entry(11, name: "Reader")
        let source = try fixture.source([app])
        XCTAssertEqual(try fixture.query([], settings).entries, [])
        XCTAssertEqual(try fixture.query([source], settings).entries, [app])
        XCTAssertEqual(try fixture.query([source], settings, text: " \t\r\n ").entries, [app])
        let limit = CatalogText.maximumUTF8Count
        let exact = String(repeating: "é", count: limit / 2)
        XCTAssertEqual(exact.utf8.count, limit)
        XCTAssertEqual(try fixture.query([source], settings, text: exact).entries, [])
        assertFailure(.invalidInput, try fixture.query([source], settings, text: exact + "x"))
        assertFailure(.invalidInput, try fixture.query([source], settings, text: "private-search\u{0000}"))
    }

    func testGlobalDefaultAndSelectedSourceDefaultUseDifferentOrderingWithoutChangingSettings() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration(.default, revision: 23)
        let first = try fixture.entry(11, name: "Zulu", order: 0, date: 1)
        let second = try fixture.entry(12, name: "Bravo", order: 1, date: 20)
        let undated = try fixture.entry(13, name: "Alfa", order: 2)
        let other = try fixture.entry(14, from: fixture.secondary, name: "Echo", order: 0, date: 30)
        let sources = try [fixture.source([undated, second, first]), fixture.source([other], id: fixture.secondary)]
        let global = try fixture.query(sources, settings)
        XCTAssertEqual(global.appliedSorting, .lastUpdated)
        XCTAssertEqual(global.entries, [other, second, first, undated])
        let scoped = try fixture.query(sources, settings, source: fixture.primary)
        XCTAssertEqual(scoped.appliedSorting, .default)
        XCTAssertEqual(scoped.entries, [first, second, undated])
        XCTAssertEqual(global.configurationRevision, .init(rawValue: 23))
        XCTAssertEqual(scoped.configurationRevision, global.configurationRevision)
        XCTAssertEqual(settings.preferredAppSorting, .default)

        let changed = try await fixture.configuration(.name, revision: 24)
        XCTAssertEqual(try fixture.query(sources, changed).entries, [undated, second, other, first])
        XCTAssertEqual(global.entries, [other, second, first, undated])
        XCTAssertEqual(global.configurationRevision, .init(rawValue: 23))
    }

    func testStableTieBreakersPreserveTheSameBundleFromDifferentSources() async throws {
        let fixture = try CatalogSearchFixture()
        let first = try fixture.entry(11, name: "Reader", developer: "Firma", bundle: "example.Reader", date: 20)
        let second = try fixture.entry(12, from: fixture.secondary, name: "Reader", developer: "Firma",
            bundle: "example.Reader", date: 20)
        let earlierBundle = try fixture.entry(13, from: fixture.secondary, name: "Reader", developer: "Firma",
            bundle: "example.AltReader", date: 20)
        let expected = [earlierBundle, first, second]
        XCTAssertEqual(first.application.key.originalBundleID, second.application.key.originalBundleID)
        XCTAssertNotEqual(first.application.key, second.application.key)
        for setting in [M09AppSorting.name, .developer, .lastUpdated, .default] {
            let config = try await fixture.configuration(setting)
            let inputs = try [
                [fixture.source([first]), fixture.source([second, earlierBundle], id: fixture.secondary)],
                [fixture.source([earlierBundle, second], id: fixture.secondary), fixture.source([first])],
                [fixture.source([second, earlierBundle], id: fixture.secondary), fixture.source([first])]
            ]
            for permutation in inputs {
                XCTAssertEqual(try fixture.query(permutation, config).entries, expected)
                XCTAssertEqual(try fixture.query(permutation, config, source: fixture.primary).entries, [first])
            }
        }
    }

    func testDeveloperOrderingUsesNameForTiesAndKeepsMissingMetadata() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration(.developer)
        let missing = try fixture.entry(11, name: "Zulu")
        let first = try fixture.entry(12, name: "Charlie", developer: "A Studio")
        let second = try fixture.entry(13, name: "Echo", developer: "A Studio")
        let last = try fixture.entry(14, name: "Alfa", developer: "Z Studio")
        let source = try fixture.source([last, second, missing, first])
        XCTAssertEqual(try fixture.query([source], settings).entries, [missing, first, second, last])
    }

    func testCategoryLabelsSortLocallyWithOtherLastAndFiltersCompose() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration(.name)
        let game = try fixture.entry(11, name: "Search Game", category: "games")
        let developer = try fixture.entry(12, name: "Search Tool", category: "developer")
        let photo = try fixture.entry(13, name: "Photo", category: "photo-video")
        let unknown = try fixture.entry(14, name: "Search Unknown", category: "private-category")
        let missing = try fixture.entry(15, name: "Other Entry")
        let foreign = try fixture.entry(16, from: fixture.secondary, name: "Search Game 2", category: "games")
        let sources = try [fixture.source([unknown, game, photo, missing, developer]),
            fixture.source([foreign], id: fixture.secondary)]
        let labels: [SearchCategoryAndSorting.Category: CatalogText] = try [
            .developer: CatalogText("Grupo 10"), .games: CatalogText("Grupo 2"),
            .photoVideo: CatalogText("Fotografia"), .other: CatalogText("A")
        ]
        let filtered = try fixture.query(sources, settings, text: "search", source: fixture.primary,
            category: .games, labels: labels)
        XCTAssertEqual(filtered.entries, [game])
        XCTAssertEqual(filtered.availableCategories, [.photoVideo, .games, .developer, .other])
        XCTAssertEqual(try fixture.query(sources, settings, source: fixture.primary, category: .other).entries,
                       [missing, unknown])
        XCTAssertEqual(try fixture.query(sources, settings, text: "never found", category: .games).availableCategories,
                       [.developer, .games, .photoVideo, .other])
        XCTAssertEqual(try fixture.query(sources, settings, source: fixture.secondary).availableCategories, [.games])
    }

    func testBlockedSourcesStayHiddenAndStaleLastGoodStillNeedsItsExactGeneration() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let current = try fixture.entry(11, name: "Last Good", category: "games")
        let blocked = try fixture.entry(12, from: fixture.secondary, name: "Hidden", category: "utilities", date: 20)
        let stale = try fixture.source([current], freshness: .stale, trust: .metadataOnly)
        let hidden = try fixture.source([blocked], id: fixture.secondary, trust: .blocked)
        let result = try fixture.query([hidden, stale], settings)
        XCTAssertEqual(result.entries, [current])
        XCTAssertEqual(result.availableCategories, [.games])
        let unavailable = try fixture.source([], id: fixture.secondary, freshness: .unavailable)
        XCTAssertEqual(try fixture.query([unavailable, stale], settings).entries, [current])
        let badGeneration = try fixture.source([current], freshness: .stale, contextGeneration: 4)
        assertFailure(.staleGeneration, try fixture.query([badGeneration], settings))
        let missingCorpus = try fixture.source([current], freshness: .unavailable)
        assertFailure(.staleGeneration, try fixture.query([missingCorpus], settings))
    }

    func testCrossScopeGenerationOperationAndRevisionInputsAreRejected() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let app = try fixture.entry(11, name: "Private App")
        let source = try fixture.source([app])
        let scoped = try fixture.request(source: fixture.primary, generation: 3)
        XCTAssertEqual(try fixture.query([source], settings, context: scoped).entries, [app])
        assertFailure(.staleGeneration, try fixture.query([source], settings, source: fixture.secondary, context: scoped))
        let accountScoped = try fixture.request(source: fixture.primary, account: fixture.account)
        let foreignAccount = try fixture.source([app], context: accountScoped)
        let foreignInstallation = try fixture.request(source: fixture.primary, installation: fixture.foreignInstallation)
        assertFailure(.staleGeneration, try fixture.query([foreignAccount], settings))
        assertFailure(.staleGeneration, try fixture.query([fixture.source([app], context: foreignInstallation)], settings))
        let wrongOperation = try fixture.request(source: fixture.primary, operation: .init(
            operationID: .init(CatalogSearchFixture.uuid(90)), attemptID: .init(CatalogSearchFixture.uuid(91))))
        assertFailure(.staleGeneration, try fixture.query([fixture.source([app], context: wrongOperation)], settings))

        let foreignSettings = try await fixture.configuration(installation: fixture.foreignInstallation)
        assertFailure(.staleGeneration, try fixture.query([source], foreignSettings))
        let newer = try fixture.entry(12, name: "Newer", revision: 6)
        assertFailure(.staleGeneration, try fixture.query([fixture.source([newer])], settings, source: fixture.secondary))
    }

    func testDuplicateIdentitiesAndIncompatibleLatestReleaseAreRejected() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration(.lastUpdated)
        let first = try fixture.entry(11, name: "Reader", date: 4)
        let duplicateKey = try fixture.entry(12, name: "Another Reader", bundle: first.application.key.originalBundleID.rawValue)
        let duplicateID = try fixture.entry(11, from: fixture.secondary, name: "Other-source Reader")
        assertFailure(.integrityFailure, try fixture.query([fixture.source([first, duplicateKey])], settings))
        assertFailure(.integrityFailure, try fixture.query(
            [fixture.source([first]), fixture.source([duplicateID], id: fixture.secondary)], settings))
        let source = try fixture.source([first])
        assertFailure(.integrityFailure, try fixture.query([source, source], settings))

        let wrongOwner = SearchCategoryAndSorting.Entry(application: duplicateKey.application, feedOrder: 1,
            latestSupportedRelease: first.latestSupportedRelease)
        assertFailure(.staleGeneration, try fixture.query([fixture.source([wrongOwner])], settings))
        let wrongPlatform = try fixture.entry(12, name: "Wrong Platform", date: 2, platform: .init("macos"))
        let wrongOS = try fixture.entry(13, name: "Too New", date: 3, minimumOS: "17")
        for entry in [wrongPlatform, wrongOS] {
            assertFailure(.staleGeneration, try fixture.query([fixture.source([entry])], settings))
        }
    }

    func testGlobalBrowseCanReadMoreSourcesThanOnePersistenceMutationBatch() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let sourceIDs = (0...OwnerMutationPlan.maximumMutations).map { offset in
            SourceID(UUID(uuid: (0x4A, 0xD6, 0x3B, 0xE2, 0x33, 0x39, 0x4C, 0xA3, 0xB9, 0, 0, 0, 0, 0xFF,
                                 UInt8(offset >> 8), UInt8(truncatingIfNeeded: offset))))
        }
        let last = try XCTUnwrap(sourceIDs.last)
        let app = try fixture.entry(11, from: last, name: "Reader")
        let sources = try sourceIDs.map { id in
            try fixture.source(id == last ? [app] : [], id: id)
        }
        XCTAssertEqual(try fixture.query(sources, settings).entries, [app])
        XCTAssertEqual(try fixture.query(Array(sources.reversed()), settings).entries, [app])
    }

    func testNonfiniteReleaseDateIsRejectedBeforeParticipatingInUpdateOrdering() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration(.lastUpdated)
        let finite = try fixture.entry(11, name: "Reader", date: 4)
        let malformed = try fixture.entry(12, name: "Another Reader", date: .nan)
        let first = try fixture.source([finite, malformed])
        let reversed = try fixture.source([malformed, finite])
        assertFailure(.invalidInput, try fixture.query([first], settings))
        assertFailure(.invalidInput, try fixture.query([reversed], settings))
    }

    func testDeadlineCancellationAndDiagnosticsDoNotPublishPartialResults() async throws {
        let fixture = try CatalogSearchFixture()
        let settings = try await fixture.configuration()
        let app = try fixture.entry(11, name: "Private App Sentinel", bundle: "example.PrivateBundle")
        let source = try fixture.source([app])
        let result = try fixture.query([source], settings)
        let diagnostics = [String(describing: source), String(reflecting: source), String(describing: result),
            String(reflecting: result), String(describing: app), String(reflecting: app)]
        let privateValues = [fixture.installation.rawValue.uuidString, fixture.primary.rawValue.uuidString,
            fixture.account.rawValue.uuidString, "Private App Sentinel", "example.PrivateBundle"]
        for diagnostic in diagnostics {
            for value in privateValues { XCTAssertFalse(diagnostic.contains(value)) }
        }

        let expired = CatalogSearchClock(instant: fixture.context.deadline.instant)
        assertFailure(.deadlineExceeded, try fixture.query([source], settings, clock: expired))
        let laterExpiry = CatalogSearchSequenceClock(expiresAfter: 2, deadline: fixture.context.deadline.instant)
        assertFailure(.deadlineExceeded, try fixture.query([source], settings, clock: laterExpiry))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try fixture.query([source], settings)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled query returned an owner result")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
            XCTAssertEqual((error as? Failure)?.effectCertainty, .cancelled)
        }

        let badText = "Private App Sentinel\u{0000}"
        do {
            _ = try fixture.query([source], settings, text: badText)
            XCTFail("Invalid query returned an owner result")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                for value in privateValues { XCTAssertFalse(diagnostic.contains(value)) }
            }
        }
        XCTAssertEqual(try fixture.query([source], settings).entries, [app])
    }

    private func assertFailure(
        _ code: FailureCode, _ expression: @autoclosure () throws -> SearchCategoryAndSorting,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual(($0 as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct CatalogSearchFixture: Sendable {
    let installation = InstallationID(uuid(101))
    let foreignInstallation = InstallationID(uuid(102))
    let account = AccountID(uuid(103))
    let primary = SourceID(uuid(1))
    let secondary = SourceID(uuid(2))
    let operatingSystem: CatalogOSVersion
    let platform = ReleasePlatformID("ios")
    let operation = OperationIdentity(operationID: .init(uuid(201)), attemptID: .init(uuid(202)))
    let context: CatalogRequestContext
    let digest: SHA256Digest

    init() throws {
        operatingSystem = try CatalogOSVersion("15.0")
        context = try CatalogRequestContext(operation: operation, scope: Scope(installationID: installation),
            generations: .init(), sourceGeneration: .init(rawValue: 0),
            deadline: .init(instant: .init(uptimeNanoseconds: 20)))
        digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
    }

    static func uuid(_ index: UInt8) -> UUID {
        UUID(uuid: (0x4A, 0xD6, 0x3B, 0xE2, 0x33, 0x39, 0x4C, 0xA3, 0xB9, 0, 0, 0, 0, 0, 0, index))
    }

    func request(source: SourceID, generation: UInt64 = 3, installation: InstallationID? = nil,
                 account: AccountID? = nil, operation: OperationIdentity? = nil) throws -> CatalogRequestContext {
        try .init(operation: operation ?? self.operation, scope: Scope(installationID: installation ?? self.installation,
            accountID: account, sourceID: source), generations: .init(), sourceGeneration: .init(rawValue: generation),
            deadline: context.deadline)
    }

    func source(
        _ entries: [SearchCategoryAndSorting.Entry], id: SourceID? = nil, freshness: CatalogFreshness = .current,
        trust: SourceTrustChoice = .metadataAndReleaseSelection, contextGeneration: UInt64 = 3,
        context: CatalogRequestContext? = nil
    ) throws -> SearchCategoryAndSorting.Source {
        let sourceID = id ?? primary
        let revision = CatalogRevision(sourceID: sourceID, revision: 5, sourceGeneration: .init(rawValue: 3), corpusDigest: digest)
        let failure = Failure(classification: .init(domain: .application, code: .integrityFailure, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        return try .init(context: context ?? request(source: sourceID, generation: contextGeneration),
            observation: .init(sourceID: sourceID, lastGoodRevision: freshness == .unavailable ? nil : revision,
                freshness: freshness, lastFailure: freshness == .current ? nil : failure), trust: trust, entries: entries)
    }

    func entry(
        _ id: UInt8, from source: SourceID? = nil, name: String, developer: String? = nil, subtitle: String? = nil,
        bundle: String? = nil, description: String? = nil, category: String? = nil, revision: UInt64 = 5,
        order: UInt32 = 0, date: TimeInterval? = nil, platform: ReleasePlatformID? = nil, minimumOS: String? = nil
    ) throws -> SearchCategoryAndSorting.Entry {
        let sourceID = source ?? primary
        let corpus = CatalogRevision(sourceID: sourceID, revision: revision,
            sourceGeneration: .init(rawValue: 3), corpusDigest: digest)
        let key = SourceApplicationKey(sourceID: sourceID, originalBundleID: .init(bundle ?? "example.App\(id)"))
        let app = try SourceApplication(id: .init(Self.uuid(id)), key: key, revision: corpus, name: .init(name),
            developer: developer.map { try CatalogText($0) }, subtitle: subtitle.map { try CatalogText($0) },
            localizedDescription: description.map { try CatalogText($0) }, category: category.map { try CatalogText($0) })
        let latest = try date.map { interval in
            try ReleaseDescriptor(id: .init(Self.uuid(id)), sourceAppID: app.id, sourceApplication: app.key,
                track: .init("stable"), version: .init("1.0.0"), build: nil, platform: platform ?? self.platform,
                descriptorDigest: .init(digest: digest), catalogRevision: corpus,
                artifactURL: XCTUnwrap(URL(string: "https://example.invalid/client.ipa")), contentDigest: nil,
                expectedByteCount: nil, operatingSystems: .init(minimum: minimumOS.map(CatalogOSVersion.init)),
                feedOrder: 0, publishedAt: Date(timeIntervalSince1970: interval))
        }
        return .init(application: app, feedOrder: order, latestSupportedRelease: latest)
    }

    func configuration(_ sorting: M09AppSorting? = nil, revision: UInt64 = 7,
                       installation: InstallationID? = nil) async throws -> M09GlobalConfiguration {
        let scope = try SettingScope(identity: Scope(installationID: installation ?? self.installation))
        let settings = try sorting.map {
            try [ConfigurationSetting(identity: .init(id: SettingID(M09Settings.set091), scope: scope),
                value: .init(string: $0.rawValue), businessOwner: .sourcesAndCatalog)]
        } ?? []
        let revision = ConfigurationRevision(rawValue: revision)
        let snapshot = try ConfigSnapshot(id: .init(scope: scope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: scope, settings: settings)
        let port = try CatalogSearchConfiguration(stored: snapshot, schema: M09Settings.configurationSchema())
        return try await M09Settings.loadGlobalConfiguration(from: port, expectedScope: scope, expectedRevision: revision)
    }

    func query(
        _ sources: [SearchCategoryAndSorting.Source], _ settings: M09GlobalConfiguration, text: String = "",
        source: SourceID? = nil, category: SearchCategoryAndSorting.Category? = nil,
        labels: [SearchCategoryAndSorting.Category: CatalogText] = [:], context: CatalogRequestContext? = nil,
        clock: any MonotonicClock = CatalogSearchClock(instant: .init(uptimeNanoseconds: 10))
    ) throws -> SearchCategoryAndSorting {
        try SearchCategoryAndSorting.query(sources: sources, context: context ?? self.context, configuration: settings,
            operatingSystem: operatingSystem, platform: platform, searchText: text, sourceID: source, category: category,
            localizedCategories: labels, locale: Locale(identifier: "pt-PT"), clock: clock)
    }
}

private struct CatalogSearchClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}

private final class CatalogSearchSequenceClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var allowedReads: Int
    private let deadline: MonotonicInstant

    init(expiresAfter: Int, deadline: MonotonicInstant) {
        allowedReads = expiresAfter
        self.deadline = deadline
    }

    func now() -> MonotonicInstant {
        lock.withLock {
            guard allowedReads > 0 else { return deadline }
            allowedReads -= 1
            return .init(uptimeNanoseconds: 10)
        }
    }
}

private struct CatalogSearchConfiguration: ConfigurationPort {
    let stored: ConfigSnapshot
    let schema: SettingSchema

    enum UnexpectedCall: Error { case invalidRead, mutation }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard scope == stored.scope, schema.validateSnapshot(stored).isEmpty else { throw UnexpectedCall.invalidRead }
        return stored
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw UnexpectedCall.mutation }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw UnexpectedCall.mutation }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw UnexpectedCall.mutation }
}
