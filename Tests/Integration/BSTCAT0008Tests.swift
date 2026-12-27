@_spi(BoundedInput) import ByStoreDomain
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTCAT0008Tests: XCTestCase {
    func testFlatFeedDefaultsLegacyReleaseAndScreenshotAndPermissionTypedValues() throws {
        let f = try FormatFixture()
        let input = f.feed(appFields: """
            "version":"1.0", "versionDate":"2024-05-01", "versionDescription":"Legacy notes",
            "downloadURL":"https://download.example/Legacy.ipa", "size":4096, "beta":true,
            "screenshotURLs":["https://images.example/legacy.png"],
            "appPermissions":{"entitlements":[{"name":"com.example.permission"}],
              "privacy":[{"name":"Camera","usageDescription":"Scan a code"}]}
            """)
        let feed = try f.decode(input)
        let app = try XCTUnwrap(feed.apps.first)
        let release = try XCTUnwrap(app.releases.first)
        XCTAssertEqual(feed.schemaVersion, 1)
        XCTAssertNil(feed.groupID)
        XCTAssertEqual(feed.context, f.input.context)
        XCTAssertEqual(feed.expectedRevision, f.policy.expectedRevision)
        XCTAssertEqual(feed.identity.normalizedURL.rawValue, "https://source.example/Feed?token=private-format")
        XCTAssertEqual(feed.originalFeed, input)
        XCTAssertEqual(feed.payloadDigest.bytes, Data(CryptoKit.SHA256.hash(data: input)))
        XCTAssertEqual(release.version.rawValue, "1.0")
        XCTAssertEqual(release.track.rawValue, "nightly")
        XCTAssertNil(release.build)
        XCTAssertNil(release.contentDigest)
        XCTAssertEqual(release.notes?.value, "Legacy notes")
        XCTAssertEqual(release.date.timeIntervalSince1970, 1_714_521_600)
        XCTAssertEqual(app.entitlements.map(\.identifier.value), ["com.example.permission"])
        XCTAssertEqual(app.privacy.first?.identifier.value, "NSCameraUsageDescription")
        XCTAssertEqual(app.privacy.first?.explanation?.value, "Scan a code")
        let screenshot = try XCTUnwrap(app.screenshots.first)
        XCTAssertEqual(screenshot.device, .iphone)
        XCTAssertEqual(screenshot.width, 750)
        XCTAssertEqual(screenshot.height, 1334)
        XCTAssertTrue(app.containsIOSMetadata)
    }

    func testModernJSON5PreservesChannelsPlatformsNewsAndExactWireMetadata() throws {
        let f = try FormatFixture()
        let input = Data("""
            {
              // Commented feeds are accepted through the pinned JSON5 form.
              name: 'Modern', version: 2, identifier: 'claimed-package-group',
              sourceURL: 'https://other.example/untrusted-origin',
              featuredApps: ['org.example.catalog', 'org.example.dormant'],
              apps: [{
                name: 'Example', bundleIdentifier: 'org.example.catalog', developerName: 'Fixture',
                localizedDescription: 'Example app', iconURL: 'https://images.example/icon.png',
                category: 'Utilities',
                releaseChannels: [
                  { track: 'stable', releases: [
                    { version: '2', date: '2025-01-03T02:03:04.25Z', size: 12,
                      downloadURL: 'https://files.example/Build.ipa?b=2&a=1',
                      sha256: '\(String(repeating: "AB", count: 32))', minOSVersion: '15.0', maxOSVersion: '17.3' },
                    { version: '2', buildVersion: 'nil', date: '2025-01-03', size: 12,
                      downloadURL: 'https://files.example/Build.ipa?b=2&a=1',
                      sha256: '\(String(repeating: "ab", count: 32))' },
                  ], },
                  { track: 'future-track', releases: [
                    { version: '2-dev', date: '2025-01-04', size: 16, downloadURL: 'https://files.example/future.ipa' }
                  ], },
                ],
                platformURLs: [
                  { platform: 'macos', downloadURL: 'https://files.example/metadata-only.zip' },
                  { platform: 'ios', downloadURL: 'https://files.example/current.ipa' },
                ],
                screenshots: { iphone: ['https://images.example/phone.png'],
                               ipad: [{ imageURL: 'https://images.example/tablet.png', width: 1200, height: 900 }] },
                appPermissions: { entitlements: { zed: ['private-format-unknown'], alpha: null },
                                  privacy: { NSCameraUsageDescription: null } },
                dormantFlag: { key: 'private-format-unknown' },
              }],
              news: [{ identifier: 'story', title: 'Update', caption: 'News body', date: '2025-01-01',
                       appID: 'org.example.catalog', url: 'https://example.test/news', notify: true }],
            }
            """.utf8)
        let feed = try f.decode(input)
        let app = try XCTUnwrap(feed.apps.first)
        XCTAssertEqual(feed.groupID?.rawValue, "claimed-package-group")
        XCTAssertEqual(feed.identity, try SourceURLIdentity(normalizing: f.input.url))
        XCTAssertEqual(feed.featuredApps?.map(\.rawValue), ["org.example.catalog"])
        XCTAssertEqual(feed.news.first?.appBundleID, app.bundleID)
        XCTAssertEqual(feed.news.first?.requestsNotification, true)
        XCTAssertEqual(feed.news.first?.item.link?.absoluteString, "https://example.test/news")
        XCTAssertEqual(feed.originalFeed, input)
        XCTAssertEqual(app.category?.value, "utilities")
        XCTAssertEqual(app.platformURLs.map(\.platform.rawValue), ["macos", "ios"])
        XCTAssertTrue(app.containsIOSMetadata)
        XCTAssertEqual(feed.validation.issues.map(\.code), [.unsupportedPlatform])
        XCTAssertEqual(app.screenshots.map(\.device), [.iphone, .ipad])
        XCTAssertNil(app.screenshots[0].width)
        XCTAssertEqual(app.screenshots[1].height, 900)
        XCTAssertEqual(app.entitlements.map(\.identifier.value), ["alpha", "zed"])
        XCTAssertNil(app.privacy.first?.explanation)
        XCTAssertEqual(app.releases.map(\.track.rawValue), ["stable", "stable", "future-track"])
        XCTAssertEqual(app.releases.map(\.build?.rawValue), [nil, "nil", nil])
        XCTAssertEqual(app.releases[0].descriptorDigest, app.releases[1].descriptorDigest)
        XCTAssertEqual(app.releases[0].downloadURL.absoluteString, "https://files.example/Build.ipa?b=2&a=1")
        XCTAssertEqual(app.releases[0].operatingSystems.minimum, try CatalogOSVersion("15.0"))
        XCTAssertEqual(app.releases[0].operatingSystems.maximum, try CatalogOSVersion("17.3"))
        XCTAssertFalse(String(describing: feed).contains("private-format"))
        XCTAssertFalse(String(reflecting: app.releases[0]).contains("files.example"))
        XCTAssertFalse(String(reflecting: app).contains("private-format"))
    }

    func testVersionArraySuppliesStableFallbackWithoutReinterpretingExplicitTracks() throws {
        let f = try FormatFixture()
        let legacy = f.release("1.2")
        let alternate = f.release("experimental")
        let both = f.feed(appFields: """
            "versions":[\(legacy)], "beta":true,
            "releaseChannels":[{"track":"new-channel","releases":[\(alternate)]}]
            """)
        let decoded = try f.decode(both)
        XCTAssertEqual(decoded.apps.first?.releases.map(\.track.rawValue), ["new-channel","stable"])
        XCTAssertEqual(decoded.apps.first?.releases.map(\.version.rawValue), ["experimental","1.2"])

        let explicit = f.feed(appFields: """
            "versions":[\(legacy)],
            "releaseChannels":[{"track":"stable","releases":[\(alternate)]}]
            """)
        XCTAssertEqual(try f.decode(explicit).apps.first?.releases.map(\.version.rawValue), ["experimental"])
        let onlyOther = f.feed(appFields: """
            "platformURLs":[{"platform":"macos","downloadURL":"https://example.test/other"}],
            "releaseChannels":[{"track":"new-channel","releases":[\(alternate)]}]
            """)
        let other = try XCTUnwrap(f.decode(onlyOther).apps.first)
        XCTAssertFalse(other.containsIOSMetadata)
        XCTAssertEqual(other.releases.map(\.track.rawValue), ["new-channel"])
    }

    func testDuplicateFieldsAndIdentitiesAndMalformedMetadataFailClosed() throws {
        let f = try FormatFixture()
        let app = f.app(fields: #""versions":[\#(f.release("1"))]"#)
        let duplicateApps = Data(#"{"name":"Feed","apps":[\#(app),\#(app)]}"#.utf8)
        expect(.duplicateIdentity) { _ = try f.decode(duplicateApps) }
        let release = f.release("1")
        expect(.duplicateIdentity) { _ = try f.decode(f.feed(appFields: #""versions":[\#(release),\#(release)]"#)) }
        let escapedDuplicate = Data(#"{name:"first", '\u006eame':"private-format", apps:[]}"#.utf8)
        expect(.invalidInput) { _ = try f.decode(escapedDuplicate) }
        let escapedBareDuplicate = Data(#"{\u006eame:"first", name:"private-format", apps:[]}"#.utf8)
        expect(.invalidInput) { _ = try f.decode(escapedBareDuplicate) }
        let wrongPermission = f.feed(appFields: #""versions":[\#(release)],"appPermissions":{"privacy":{"NSCameraUsageDescription":3}}"#)
        expect(.invalidInput) { _ = try f.decode(wrongPermission) }
        let wrongDigest = f.feed(appFields: #""versions":[\#(f.release("1", additional: ",\"sha256\":\"private-format-invalid-hash\""))]"#)
        expect(.integrityFailure) { _ = try f.decode(wrongDigest) }
        let badURL = f.feed(appFields: #""versions":[\#(f.release("1", url: "file:///private-format"))]"#)
        expect(.invalidInput) { _ = try f.decode(badURL) }
        let badRange = f.feed(appFields: #""versions":[\#(f.release("1", additional: ",\"minOSVersion\":\"17\",\"maxOSVersion\":\"15\""))]"#)
        expect(.invalidInput) { _ = try f.decode(badRange) }
        let invalidDay = f.feed(appFields: #""versions":[\#(f.release("1", date: "2025-02-30"))]"#)
        expect(.invalidInput) { _ = try f.decode(invalidDay) }
        let marketWithoutBuild = f.feed(appFields: #""marketplaceID":"opaque","versions":[\#(release)]"#)
        expect(.invalidInput) { _ = try f.decode(marketWithoutBuild) }
        let emptyTrack = f.feed(appFields: #""releaseChannels":[{"track":"stable","releases":[]}]"#)
        expect(.invalidInput) { _ = try f.decode(emptyTrack) }
    }

    func testInputBudgetAndOptInJSON5DoNotRelaxStrictConsumers() throws {
        let f = try FormatFixture()
        let json5 = Data("{name:'Fixtures', apps:[],}".utf8)
        let exact = try FetchPolicy(context: f.input.context, expectedRevision: 7, responseByteLimit: UInt64(json5.count))
        let under = try FetchPolicy(context: f.input.context, expectedRevision: 7, responseByteLimit: UInt64(json5.count - 1))
        XCTAssertNoThrow(try f.decode(json5, policy: exact))
        expect(.invalidInput) { _ = try f.decode(json5, policy: under) }
        XCTAssertFalse(BoundedJSONMembers.accepts(json5, maximumBytes: 2_000, maximumArrayCount: 20, maximumMembers: 30))

        let malformedRegistry = Data(#"{"servers":[{"name\x":"private-format","address":"https://provider.example/"}]}"#.utf8)
        XCTAssertThrowsError(try ProviderSettings.importRegistryJSON(malformedRegistry)) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
            XCTAssertEqual((error as? Failure)?.domain, .configuration)
            XCTAssertFalse(String(describing: error).contains("private-format"))
            XCTAssertFalse(String(reflecting: error).contains("private-format"))
        }

        let maximum = OwnerMutationPlan.maximumMutations
        let accepted = "[" + Array(repeating: "null", count: maximum).joined(separator: ",") + "]"
        let rejected = "[" + Array(repeating: "null", count: maximum + 1).joined(separator: ",") + "]"
        XCTAssertNoThrow(try f.decode(Data("{name:'Fixtures', opaque:\(accepted)}".utf8)))
        expect(.invalidInput) { _ = try f.decode(Data("{name:'Fixtures', opaque:\(rejected)}".utf8)) }
        let nested = String(repeating: "[", count: 34) + "null" + String(repeating: "]", count: 34)
        expect(.invalidInput) { _ = try f.decode(Data("{name:'Fixtures', opaque:\(nested)}".utf8)) }
        let excessive = f.feed(appFields: #""versions":[\#(f.release("1", size: ArchivePolicy.maximumCompressedInputBytes + 1))]"#)
        expect(.invalidInput) { _ = try f.decode(excessive) }
    }

    func testStalePolicyDeadlineAndCancellationDoNotReturnAPartialDecode() async throws {
        let f = try FormatFixture()
        let payload = Data(#"{"name":"Valid empty catalog"}"#.utf8)
        let staleContext = CatalogRequestContext(operation: f.input.context.operation, scope: f.input.context.scope,
            generations: f.input.context.generations, sourceGeneration: .init(rawValue: 3), deadline: f.input.context.deadline)
        let stale = try FetchPolicy(context: staleContext, expectedRevision: 7)
        expect(.staleGeneration) { _ = try f.decode(payload, policy: stale) }

        let expired = try FormatFixture(deadline: MonotonicDeadline(instant: .init(uptimeNanoseconds: 10)))
        expect(.deadlineExceeded) { _ = try expired.decode(payload) }

        let cancelling = Task.detached {
            withUnsafeCurrentTask { task in task?.cancel() }
            return try f.decode(payload)
        }
        let result = await cancelling.result
        guard case .failure(let failure) = result else { return XCTFail("Cancelled decoding returned a value.") }
        XCTAssertEqual((failure as? Failure)?.code, .cancelled)
        XCTAssertEqual((failure as? Failure)?.effectCertainty, .cancelled)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ attempt: () throws -> Void) {
        XCTAssertThrowsError(try attempt(), file: file, line: line) { error in
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-format"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-format"), file: file, line: line)
        }
    }
}

private struct FormatFixture: Sendable {
    let input: SourceInput
    let policy: FetchPolicy
    let clock = SourceFormatClock()

    init(deadline: MonotonicDeadline = .init(instant: .init(uptimeNanoseconds: 10_000_000))) throws {
        let context = CatalogRequestContext(operation: OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: try Scope(installationID: InstallationID(UUID()), sourceID: SourceID(UUID())),
            generations: ContextGenerations(), sourceGeneration: .init(rawValue: 2), deadline: deadline)
        let url = try XCTUnwrap(URL(string: "https://Source.example:443/Feed?token=private-format"))
        input = SourceInput(url: url, context: context)
        policy = try FetchPolicy(context: context, expectedRevision: 7)
    }

    func decode(_ data: Data, policy: FetchPolicy? = nil) throws -> DecodedCatalogSource {
        try LegacyAndModernSourceFormats.decode(data, input: input, policy: policy ?? self.policy, clock: clock)
    }

    func feed(appFields: String) -> Data { Data(#"{"name":"Source","apps":[\#(app(fields: appFields))]}"#.utf8) }

    func app(fields: String) -> String {
        """
        {"name":"Fixture","bundleIdentifier":"org.example.catalog","developerName":"Example",
         "localizedDescription":"App description","iconURL":"https://images.example/icon.png",\(fields)}
        """
    }

    func release(_ version: String, url: String = "https://files.example/App.ipa", size: UInt64 = 512,
                 date: String = "2024-05-01", additional: String = "") -> String {
        #"{"version":"\#(version)","date":"\#(date)","downloadURL":"\#(url)","size":\#(size)\#(additional)}"#
    }
}

private struct SourceFormatClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}
