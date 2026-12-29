@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor final class T10ContractAcceptanceTests: XCTestCase {
    func testCanonicalSourceURLsPreserveQueryOrderCaseAndReservedEscapes() throws {
        let cases = [
            ("HTTPS://CATALOG.example:443/a/../Feed?q=A%2fb&x=3&x=2#fragment",
             "https://catalog.example/Feed?q=A%2Fb&x=3&x=2"),
            ("http://catalog.example:80?x=&x=1", "http://catalog.example/?x=&x=1"),
            ("https://catalog.example:8443/%7Eowner/%2f", "https://catalog.example:8443/~owner/%2F")
        ]
        for (raw, expected) in cases {
            let actual = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: raw)))
            XCTAssertEqual(actual.normalizedURL.rawValue, expected)
        }
        let first = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://catalog.example/?x=1&x=2")))
        let second = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://catalog.example/?x=2&x=1")))
        XCTAssertNotEqual(first, second)
    }

    func testAliasHistoryAndCanonicalCollisionRetainTheExistingOwner() async throws {
        let current = try SourceURLIdentity(acceptedNormalizedURL: .init(rawValue: "https://catalog.example/new"), normalizerRevision: 2)
        let old = try SourceURLIdentity(acceptedNormalizedURL: .init(rawValue: "https://catalog.example/old"), normalizerRevision: 1)
        let migrated = try SourceURLAliasSet(current: old).migrating(to: current)
        XCTAssertTrue(migrated.accepts(old))
        XCTAssertTrue(migrated.accepts(current))
        XCTAssertEqual(migrated.acceptedAliases, [old])
        XCTAssertThrowsError(try SourceURLAliasSet(current: current, acceptedAliases: [old, old]))

        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let saved = try await f.add(opened, payload: f.feed(), at: "https://catalog.example/Feed?q=redacted&x=1")
        let before = try await opened.catalog.revision(deadline: f.deadline)
        await expect(.duplicateIdentity) {
            _ = try await f.preview(opened, payload: f.feed(), at: "https://CATALOG.example:443/Feed?q=redacted&x=1#anchor")
        }
        let after = try await opened.catalog.revision(deadline: f.deadline)
        let record = try await opened.catalog.source(saved.id, deadline: f.deadline)
        XCTAssertEqual(after, before)
        XCTAssertEqual(record, saved)
        try await opened.store.close()
    }

    func testLegacyAndCurrentFeedsDeliverDistinctBuildAndTrackFieldsWithoutRewritingBytes() throws {
        let f = try SourceDetailFixture()
        let legacy = Data("""
        {"name":"Fixture","apps":[{"name":"Sample","bundleIdentifier":"example.Sample",
        "developerName":"Fixture","localizedDescription":"Legacy sample application","iconURL":"https://assets.example/icon.png",
        "version":"daily.legacy","versionDate":"2025-01-03","versionDescription":"Legacy","downloadURL":"https://assets.example/app.ipa","size":20}]}
        """.utf8)
        let modern = try checkpointFeed(f, version: "nightly.latest", decorate: { app in
            app["releaseChannels"] = [["track": "nightly", "releases": [
                ["version": "HEAD-2025", "buildVersion": "91", "date": "2025-01-04", "size": 20,
                 "downloadURL": "https://assets.example/nightly.ipa"]
            ]]]
        })
        let old = try decode(legacy, with: f)
        let new = try decode(modern, with: f)
        XCTAssertEqual(old.schemaVersion, 1)
        XCTAssertEqual(new.schemaVersion, 2)
        XCTAssertEqual(old.originalFeed, legacy)
        XCTAssertEqual(new.originalFeed, modern)
        let a = try XCTUnwrap(old.apps.first)
        let b = try XCTUnwrap(new.apps.first)
        XCTAssertEqual(a.releases.map(\.version.rawValue), ["daily.legacy"])
        XCTAssertNil(a.releases.first?.build)
        XCTAssertEqual(a.releases.map(\.track.rawValue), ["stable"])
        XCTAssertEqual(b.releases.map(\.track.rawValue), ["nightly", "stable"])
        XCTAssertEqual(b.releases.map(\.version.rawValue), ["HEAD-2025", "nightly.latest"])
        XCTAssertEqual(b.releases.first?.build?.rawValue, "91")
    }

    func testDuplicateApplicationIdentityIsRejectedBeforeAdmission() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: checkpointFeed(f)) as? [String: Any])
        let first = try XCTUnwrap((body["apps"] as? [[String: Any]])?.first)
        var duplicate = first
        duplicate["name"] = "Second app claiming the same identity"
        body["apps"] = [first, duplicate]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let before = try await opened.catalog.revision(deadline: f.deadline)
        await expect(.duplicateIdentity) { _ = try await f.preview(opened, payload: payload) }
        let after = try await opened.catalog.revision(deadline: f.deadline)
        XCTAssertEqual(after, before)
        try await opened.store.close()
    }

    func testOrderedHistoryResolvesOSAndBuildWithoutInventingSemverOrAnActivePledge() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let payload = try checkpointFeed(f, decorate: { app in
            app["isPledgeRequired"] = true
            app["isPledged"] = true
            app["versions"] = [
                ["version": "daily", "minOSVersion": "17.0", "date": "2025-01-03", "size": 20,
                 "downloadURL": "https://assets.example/current.ipa"],
                ["version": "daily", "buildVersion": "92", "minOSVersion": "15.0", "date": "2025-01-02", "size": 20,
                 "downloadURL": "https://assets.example/compatible.ipa"]
            ]
        })
        let committed = try await f.add(opened, payload: payload)
        let key = try XCTUnwrap(committed.applications.first)
        let context = try f.context(source: committed.id, app: key)
        let query = try ReleaseQuery(sourceApplication: key, channel: .init("stable"), targetOS: CatalogOSVersion("15.0"),
            platform: .init("ios"), catalogRevision: XCTUnwrap(committed.lastGood), context: context)
        let app = try await opened.catalog.application(key, context: context)
        let history = try await opened.catalog.releaseHistory(query)
        let eligible = try await opened.catalog.releases(query)
        XCTAssertEqual(history.map(\.key.version.rawValue), ["daily", "daily"])
        XCTAssertEqual(history.map(\.key.build?.rawValue), [nil, "92"])
        XCTAssertEqual(eligible.map(\.key.build?.rawValue), ["92"])
        XCTAssertEqual(app?.pledge.enforcement, .inert)
        XCTAssertEqual(app?.pledge.isRequired, false)
        XCTAssertEqual(app?.pledge.legacyClaim?.isRequired, true)
        let fixtureBytes = try checkpointFeed(f, decorate: { app in
            app["marketplaceID"] = "checkpoint-private-sentinel"
            app["versions"] = [["version": "daily", "buildVersion": "92", "date": "2025-01-02", "size": 20,
                                "downloadURL": "https://assets.example/compatible.ipa"]]
        })
        var auditBody = try XCTUnwrap(JSONSerialization.jsonObject(with: fixtureBytes) as? [String: Any])
        let auditApplications = try XCTUnwrap(auditBody["apps"] as? [[String: Any]])
        auditBody["apps"] = [try XCTUnwrap(auditApplications.first)]
        let audit = try decode(JSONSerialization.data(withJSONObject: auditBody, options: .sortedKeys), with: f)
        XCTAssertTrue(try ConditionalSourceFlavorValidation.report(audit, flavor: .marketplaceReference, clock: f.clock).isAdmissible)
        XCTAssertFalse(try ConditionalSourceFlavorValidation.report(audit, flavor: .ordinary, clock: f.clock).isAdmissible)
        XCTAssertFalse(String(reflecting: audit).contains("checkpoint-private-sentinel"))
        try await opened.store.close()
    }

    private func decode(_ data: Data, with f: SourceDetailFixture) throws -> DecodedCatalogSource {
        let input = try SourceInput(url: XCTUnwrap(URL(string: "https://source.example/feed")), context: f.context())
        return try LegacyAndModernSourceFormats.decode(data, input: input,
            policy: .init(context: input.context, expectedRevision: 0), clock: f.clock)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("checkpoint-private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

func checkpointFeed(_ fixture: SourceDetailFixture, version: String = "1.0", news: [[String: Any]] = [],
                    includeApps: Bool = true, decorate: ((inout [String: Any]) -> Void)? = nil) throws -> Data {
    var body = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture.feed()) as? [String: Any])
    var applications = try XCTUnwrap(body["apps"] as? [[String: Any]])
    var first = try XCTUnwrap(applications.first)
    first["versions"] = [["version": version, "date": "2025-01-03", "size": 20,
                          "downloadURL": "https://assets.example/first.ipa"]]
    decorate?(&first)
    applications[0] = first
    body["version"] = 2
    body["apps"] = includeApps ? applications : []
    body["news"] = news
    return try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
}
