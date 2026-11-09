import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTCAT0018Tests: XCTestCase {
    func testURLIdentityAppliesAcceptedCanonicalizationAndKeepsQuerySecretsRedacted() throws {
        let identity = try SourceURLIdentity(normalizing: XCTUnwrap(URL(
            string: "HTTPS://Bücher.example:443/a/../B%7e?token=A%2f&x=%7e#private-fragment"
        )))

        XCTAssertEqual(
            identity.normalizedURL.rawValue,
            "https://xn--bcher-kva.example/B~?token=A%2F&x=~"
        )
        XCTAssertEqual(identity.normalizerRevision, SourceURLIdentity.currentNormalizerRevision)
        XCTAssertTrue(identity.hasQuery)
        XCTAssertFalse(String(describing: identity).contains("token"))
        XCTAssertFalse(String(reflecting: identity).contains("private-fragment"))
    }

    func testURLIdentityRemovesDefaultPortsButPreservesNonDefaultPortsAndPathCase() throws {
        let https = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "HTTPS://Example.COM:443/App/")))
        let http = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "http://Example.COM:80/App/")))
        let customPort = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://Example.COM:8443/App/")))
        let lowerPath = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://example.com/app/")))

        XCTAssertEqual(https.normalizedURL.rawValue, "https://example.com/App/")
        XCTAssertEqual(http.normalizedURL.rawValue, "http://example.com/App/")
        XCTAssertEqual(customPort.normalizedURL.rawValue, "https://example.com:8443/App/")
        XCTAssertNotEqual(https, lowerPath)
    }

    func testURLIdentityUsesNontransitionalUTS46MappingsForInternationalHosts() throws {
        let sharpS = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://faß.de/")))
        let widthMapped = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://ＦＯＯ.example/")))

        XCTAssertEqual(sharpS.normalizedURL.rawValue, "https://xn--fa-hia.de/")
        XCTAssertEqual(widthMapped.normalizedURL.rawValue, "https://foo.example/")
    }

    func testURLIdentityPreservesQueryOrderDuplicatesCaseAndReservedEscapes() throws {
        let first = try SourceURLIdentity(normalizing: XCTUnwrap(URL(
            string: "https://example.com/feed?A=one&A=two&b=%2f"
        )))
        let reordered = try SourceURLIdentity(normalizing: XCTUnwrap(URL(
            string: "https://example.com/feed?A=two&A=one&b=%2F"
        )))
        let changedCase = try SourceURLIdentity(normalizing: XCTUnwrap(URL(
            string: "https://example.com/feed?a=one&A=two&b=%2F"
        )))

        XCTAssertEqual(first.normalizedURL.rawValue, "https://example.com/feed?A=one&A=two&b=%2F")
        XCTAssertNotEqual(first, reordered)
        XCTAssertNotEqual(first, changedCase)
    }

    func testURLIdentityUsesRootForEmptyPathAndStripsFragment() throws {
        let identity = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://example.com#fragment")))
        XCTAssertEqual(identity.normalizedURL.rawValue, "https://example.com/")
    }

    func testURLIdentityRejectsUnsupportedMalformedCredentialAndNonSTD3Hosts() throws {
        let values = [
            "file:///tmp/source.json",
            "ftp://example.com/feed.json",
            "https://user:password@example.com/feed.json",
            "https://bad_host.example/feed.json",
            "https:///missing-host"
        ]

        for value in values {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try SourceURLIdentity(normalizing: url), value) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try SourceURLIdentity(normalizing: URL(fileURLWithPath: "/tmp/feed.json"))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testURLIdentitySupportsIPv6AndRejectsInvalidPorts() throws {
        let identity = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "http://[2001:db8::1]:80/feed")))
        XCTAssertEqual(identity.normalizedURL.rawValue, "http://[2001:db8::1]/feed")
        XCTAssertThrowsError(try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://example.com:99999/feed"))))
    }

    func testURLAliasMigrationPreservesPriorAcceptedIdentityAndRejectsCollisions() throws {
        let old = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://legacy.example/feed")))
        let set = try SourceURLAliasSet(current: old)
        let next = try SourceURLIdentity(
            acceptedNormalizedURL: NormalizedSourceURL(rawValue: "https://new.example/feed"),
            normalizerRevision: 2
        )
        let migrated = try set.migrating(to: next)

        XCTAssertEqual(migrated.current, next)
        XCTAssertTrue(migrated.accepts(old))
        XCTAssertTrue(migrated.accepts(next))
        XCTAssertThrowsError(try SourceURLAliasSet(current: next, acceptedAliases: [next]))
        XCTAssertThrowsError(try set.migrating(to: old))
        let sameURLNextRevision = try SourceURLIdentity(
            acceptedNormalizedURL: old.normalizedURL,
            normalizerRevision: 2
        )
        let unchanged = try set.migrating(to: sameURLNextRevision)
        XCTAssertTrue(unchanged.accepts(old))
    }

    func testSourceRequestContextRejectsStaleScopeGenerationsAndSourceGeneration() throws {
        let fixture = try CatalogFixture()
        XCTAssertNoThrow(try fixture.context.validate(
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        ))

        XCTAssertThrowsError(try fixture.context.validate(
            currentScope: fixture.otherSourceScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.context.validate(
            currentScope: fixture.installationScope,
            currentGenerations: ContextGenerations(account: AccountGeneration(rawValue: 99)),
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.context.validate(
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: SourceGeneration(rawValue: fixture.sourceGeneration.rawValue + 1),
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testSourceRequestContextDeadlineExpiryIsInclusiveAndTyped() throws {
        let fixture = try CatalogFixture()
        let atDeadline = fixture.deadline.instant
        XCTAssertThrowsError(try fixture.context.validate(
            currentScope: fixture.sourceScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: atDeadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
            XCTAssertEqual(($0 as? Failure)?.domain, .cancellation)
        }
    }

    func testSourceRequestContextHonorsTaskCancellation() async throws {
        let fixture = try CatalogFixture()
        let failure = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try fixture.context.validate(
                    currentScope: fixture.installationScope,
                    currentGenerations: fixture.generations,
                    currentSourceGeneration: fixture.sourceGeneration,
                    at: fixture.now
                )
                return nil as Failure?
            } catch let failure as Failure {
                return failure
            } catch {
                return nil as Failure?
            }
        }.value

        XCTAssertEqual(failure?.code, .cancelled)
        XCTAssertEqual(failure?.effectCertainty, .cancelled)
    }

    func testCandidateFreezesRedirectChainSchemaGroupAndValidation() throws {
        let fixture = try CatalogFixture()
        let start = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://source.example/feed")))
        let middle = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://cdn.example/feed")))
        let end = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://cdn.example/v2/feed")))
        let redirects = [
            try SourceRedirectEvidence(from: start, to: middle, statusCode: 302),
            try SourceRedirectEvidence(from: middle, to: end, statusCode: 307)
        ]
        let report = try SourceValidationReport(issues: [
            SourceValidationIssue(code: .unknownOptionalField, severity: .warning)
        ])
        let candidate = try SourceCandidate(
            id: CatalogFixture.uuid(50),
            revision: fixture.digest(51),
            requestIdentity: start,
            finalIdentity: end,
            redirects: redirects,
            schemaDigest: fixture.digest(52),
            declaredGroupID: try SourceGroupID("feed-owner"),
            validation: report,
            context: fixture.context
        )

        XCTAssertEqual(candidate.redirects, redirects)
        XCTAssertEqual(candidate.schemaDigest, fixture.digest(52))
        XCTAssertEqual(candidate.declaredGroupID?.rawValue, "feed-owner")
        XCTAssertTrue(candidate.validation.isAdmissible)
    }

    func testCandidateRejectsBrokenOrOversizedRedirectChains() throws {
        let fixture = try CatalogFixture()
        let start = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://source.example/feed")))
        let middle = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://cdn.example/feed")))
        let end = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://other.example/feed")))
        let validation = try SourceValidationReport(issues: [])
        let broken = [try SourceRedirectEvidence(from: start, to: middle, statusCode: 302)]

        XCTAssertThrowsError(try SourceCandidate(
            id: CatalogFixture.uuid(53), revision: fixture.digest(54), requestIdentity: start,
            finalIdentity: end, redirects: broken, schemaDigest: fixture.digest(55),
            declaredGroupID: nil, validation: validation, context: fixture.context
        ))
        let longChain = try (0...SourceCandidate.maximumRedirects).map { index in
            let from = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://host\(index).example/feed")))
            let to = try SourceURLIdentity(normalizing: XCTUnwrap(URL(string: "https://host\(index + 1).example/feed")))
            return try SourceRedirectEvidence(from: from, to: to, statusCode: 302)
        }
        XCTAssertThrowsError(try SourceCandidate(
            id: CatalogFixture.uuid(56), revision: fixture.digest(57),
            requestIdentity: longChain[0].from, finalIdentity: longChain.last!.to,
            redirects: longChain, schemaDigest: fixture.digest(58), declaredGroupID: nil,
            validation: validation, context: fixture.context
        ))
        XCTAssertThrowsError(try SourceRedirectEvidence(from: start, to: middle, statusCode: 200))
    }

    func testValidationReportBoundsIssuesAndKeepsStableCodesOnly() throws {
        let valid = try SourceValidationReport(issues: [
            SourceValidationIssue(code: .unknownOptionalField, severity: .warning)
        ])
        let blocked = try SourceValidationReport(issues: [
            SourceValidationIssue(code: .blockedSource, severity: .blocking)
        ])
        XCTAssertTrue(valid.isAdmissible)
        XCTAssertFalse(blocked.isAdmissible)
        XCTAssertThrowsError(try SourceValidationReport(issues: [
            SourceValidationIssue(code: .invalidURL, severity: .blocking),
            SourceValidationIssue(code: .invalidURL, severity: .blocking)
        ]))
        XCTAssertThrowsError(try SourceValidationReport(issues: Array(
            repeating: SourceValidationIssue(code: .invalidURL, severity: .warning),
            count: SourceValidationReport.maximumIssues + 1
        )))
    }

    func testConsentBindsExactCandidateAttemptAndScope() throws {
        let fixture = try CatalogFixture()
        try fixture.consent.validate(
            for: fixture.candidate,
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )
        let otherAttemptContext = try fixture.context(attempt: 99)
        XCTAssertThrowsError(try SourceConsent(
            decisionID: fixture.decisionID,
            candidate: fixture.candidate,
            trustChoice: .metadataOnly,
            context: otherAttemptContext,
            expiresAt: fixture.deadline
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testConsentRejectsCandidateRevisionMismatchExpiryAndBlockedChoice() throws {
        let fixture = try CatalogFixture()
        let replacement = try SourceCandidate(
            id: fixture.candidate.id,
            revision: fixture.digest(60),
            requestIdentity: fixture.identity,
            finalIdentity: fixture.identity,
            redirects: [],
            schemaDigest: fixture.digest(61),
            declaredGroupID: fixture.candidate.declaredGroupID,
            validation: fixture.candidate.validation,
            context: fixture.context
        )
        XCTAssertThrowsError(try fixture.consent.validate(
            for: replacement,
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try fixture.consent.validate(
            for: fixture.candidate,
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.consent.expiresAt.instant
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        let blocked = try SourceConsent(
            decisionID: fixture.decisionID,
            candidate: fixture.candidate,
            trustChoice: .blocked,
            context: fixture.context,
            expiresAt: fixture.consent.expiresAt
        )
        XCTAssertThrowsError(try blocked.validate(
            for: fixture.candidate,
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
    }

    func testSourceGroupAndTextRejectMalformedOrUnboundedValues() throws {
        XCTAssertThrowsError(try SourceGroupID(""))
        XCTAssertThrowsError(try SourceGroupID(String(repeating: "g", count: 256)))
        XCTAssertThrowsError(try CatalogText("bad\u{0000}value"))
        XCTAssertThrowsError(try CatalogText(String(repeating: "x", count: CatalogText.maximumUTF8Count + 1)))
        XCTAssertThrowsError(try CatalogText("large", maximumUTF8Count: Int.max))
        XCTAssertThrowsError(try SourceGroupID("bad\ngroup"))
        XCTAssertThrowsError(try CatalogNewsItem(
            identifier: CatalogText("bad\nidentifier"),
            title: CatalogText("title"),
            body: CatalogText("body")
        ))
        XCTAssertNoThrow(try CatalogText("line one\nline two"))
    }

    func testSourceApplicationIsSourceScopedAndRetainsLegacyMetadataWithoutEnablingAuth() throws {
        let fixture = try CatalogFixture()
        let application = try fixture.application()
        XCTAssertEqual(application.key.sourceID, fixture.sourceID)
        XCTAssertFalse(application.pledge.isRequired)
        XCTAssertFalse(application.marketplace.isMarketplace)
        XCTAssertEqual(application.permissions.count, 1)
        XCTAssertEqual(application.screenshots.count, 1)
        XCTAssertEqual(application.news.count, 1)

        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: fixture.otherAppKey,
            revision: fixture.revision,
            name: try CatalogText("Other source app")
        ))
        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: fixture.appKey,
            revision: fixture.revision,
            name: try CatalogText("Duplicate news"),
            news: [try fixture.newsItem(), try fixture.newsItem()]
        ))
    }

    func testSourceApplicationBoundsAggregateUntrustedMetadataAndCollections() throws {
        let fixture = try CatalogFixture()
        let hugeNews = try CatalogNewsItem(
            identifier: CatalogText("large-news"),
            title: CatalogText(String(repeating: "t", count: CatalogText.maximumUTF8Count)),
            body: CatalogText(String(repeating: "b", count: CatalogText.maximumUTF8Count))
        )
        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: fixture.appKey,
            revision: fixture.revision,
            name: CatalogText("Sample"),
            news: Array(repeating: hugeNews, count: 2)
        ))
        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: fixture.appKey,
            revision: fixture.revision,
            name: CatalogText("Sample"),
            permissions: try (0..<129).map { index in
                try CatalogPermission(identifier: CatalogText("permission-\(index)"))
            }
        ))
    }

    func testOSVersionsNormalizeTrailingZerosCompareNumericallyAndBoundRanges() throws {
        let fifteen = try CatalogOSVersion("15")
        let fifteenZero = try CatalogOSVersion("15.0.0")
        let fifteenTen = try CatalogOSVersion("15.10")
        let range = try CatalogOSRange(minimum: fifteenZero, maximum: CatalogOSVersion("17.4"))

        XCTAssertEqual(fifteen, fifteenZero)
        XCTAssertLessThan(fifteenTen, try CatalogOSVersion("16"))
        XCTAssertTrue(range.contains(fifteen))
        XCTAssertFalse(range.contains(try CatalogOSVersion("18")))
        XCTAssertThrowsError(try CatalogOSVersion("15..1"))
        XCTAssertThrowsError(try CatalogOSVersion("015.0"))
        XCTAssertThrowsError(try CatalogOSVersion("1.2.3.4.5"))
        XCTAssertThrowsError(try CatalogOSRange(minimum: CatalogOSVersion("18"), maximum: CatalogOSVersion("17")))
    }

    func testReleaseQueryRequiresMatchingSourceApplicationAndCatalogRevision() throws {
        let fixture = try CatalogFixture()
        let query = try fixture.releaseQuery()
        XCTAssertEqual(query.sourceApplication, fixture.appKey)
        XCTAssertEqual(query.channel, fixture.track)
        XCTAssertEqual(query.catalogRevision, fixture.revision)

        XCTAssertThrowsError(try ReleaseQuery(
            sourceApplication: fixture.otherAppKey,
            targetOS: fixture.osVersion,
            platform: fixture.platform,
            catalogRevision: fixture.revision,
            context: fixture.context
        ))
        let staleRevision = CatalogRevision(
            sourceID: fixture.sourceID,
            revision: fixture.revision.revision,
            sourceGeneration: SourceGeneration(rawValue: fixture.sourceGeneration.rawValue + 1),
            corpusDigest: fixture.digest(62)
        )
        XCTAssertThrowsError(try ReleaseQuery(
            sourceApplication: fixture.appKey,
            targetOS: fixture.osVersion,
            platform: fixture.platform,
            catalogRevision: staleRevision,
            context: fixture.context
        ))
    }

    func testReleaseQueryBoundsPageSizeAndPreservesUnknownChannelIdentifiers() throws {
        let fixture = try CatalogFixture()
        let query = try fixture.releaseQuery(limit: 1, channel: ReleaseTrackID("future-preview-track"))
        XCTAssertEqual(query.limit, 1)
        XCTAssertEqual(query.channel?.rawValue, "future-preview-track")
        XCTAssertThrowsError(try fixture.releaseQuery(limit: ReleaseQuery.maximumResults + 1)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.releaseQuery(limit: 0))
    }

    func testReleaseDescriptorFreezesSourceAwareIdentityAndAcquisitionSpec() throws {
        let fixture = try CatalogFixture()
        let release = try fixture.release()
        let spec = try release.select(for: fixture.target(), at: fixture.now)

        XCTAssertEqual(release.key.sourceApplication, fixture.appKey)
        XCTAssertEqual(release.key.version, fixture.version)
        XCTAssertEqual(release.key.build, fixture.build)
        XCTAssertEqual(spec.releaseID, fixture.releaseID)
        XCTAssertEqual(spec.expectedDigest, fixture.contentDigest)
        XCTAssertEqual(spec.expectedByteCount, 8_192)
        XCTAssertEqual(spec.operation, fixture.operation)
        XCTAssertEqual(spec.scope, fixture.appScope)
        XCTAssertEqual(spec.generations, fixture.generations)
        XCTAssertEqual(spec.deadline, fixture.deadline)
        guard case .remote(let source) = spec.source else { return XCTFail("Expected remote acquisition") }
        XCTAssertEqual(source.absoluteString, release.artifactURL.absoluteString)
    }

    func testReleaseDescriptorRejectsMalformedIdentifiersButRetainsUnknownPlatform() throws {
        let fixture = try CatalogFixture()
        XCTAssertThrowsError(try fixture.release(version: ReleaseVersion("")))
        XCTAssertThrowsError(try fixture.release(track: ReleaseTrackID("bad\ntrack")))
        XCTAssertThrowsError(try fixture.release(build: ReleaseBuild("")))
        let futurePlatform = try fixture.release(platform: ReleasePlatformID("future-ios-platform"))
        XCTAssertEqual(futurePlatform.key.platform.rawValue, "future-ios-platform")
        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: SourceApplicationKey(
                sourceID: fixture.sourceID,
                originalBundleID: OriginalBundleID("malformed bundle id")
            ),
            revision: fixture.revision,
            name: CatalogText("Bad bundle")
        ))
    }

    func testReleaseSelectionRejectsWrongSourcePlatformRangeRevisionAndDeadline() throws {
        let fixture = try CatalogFixture()
        let release = try fixture.release()

        XCTAssertThrowsError(try release.select(for: fixture.target(app: fixture.otherAppKey), at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try release.select(for: fixture.target(platform: ReleasePlatformID("tvos")), at: fixture.now))
        XCTAssertThrowsError(try release.select(for: fixture.target(os: CatalogOSVersion("18")), at: fixture.now))
        XCTAssertThrowsError(try release.select(for: fixture.target(revision: CatalogRevision(
            sourceID: fixture.sourceID,
            revision: fixture.revision.revision + 1,
            sourceGeneration: fixture.sourceGeneration,
            corpusDigest: fixture.digest(63)
        )), at: fixture.now))
        XCTAssertThrowsError(try release.select(for: fixture.target(), at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testMissingReleaseDigestRemainsExplicitlyUnauthenticated() throws {
        let fixture = try CatalogFixture()
        let release = try fixture.release(includesDigest: false)
        let spec = try release.select(for: fixture.target(), at: fixture.now)

        XCTAssertNil(release.contentDigest)
        XCTAssertNil(spec.expectedDigest)
        XCTAssertEqual(spec.releaseID, fixture.releaseID)
    }

    func testHTTPReleaseSelectionRequiresMatchingExplicitOriginConsent() throws {
        let fixture = try CatalogFixture()
        let release = try fixture.release(url: XCTUnwrap(URL(string: "http://catalog.example/apps/demo.ipa?ticket=secret")))
        XCTAssertThrowsError(try release.select(for: fixture.target(), at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let consent = try HTTPOriginConsent(
            id: CatalogFixture.uuid(70),
            origin: XCTUnwrap(URL(string: "http://catalog.example")),
            scope: fixture.appScope,
            generations: fixture.generations,
            consentedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let spec = try release.select(for: fixture.target(httpOriginConsent: consent), at: fixture.now)
        guard case .remote(let url) = spec.source else { return XCTFail("Expected remote source") }
        XCTAssertTrue(url.absoluteString.contains("ticket=secret"))
        XCTAssertFalse(String(describing: release).contains("ticket=secret"))
        XCTAssertFalse(String(reflecting: spec).contains("ticket=secret"))
    }

    func testFetchPolicyBoundsRedirectsResponseBytesAndSourceOwnership() throws {
        let fixture = try CatalogFixture()
        XCTAssertNoThrow(try fixture.fetchPolicy())
        XCTAssertThrowsError(try FetchPolicy(
            context: fixture.context,
            expectedRevision: fixture.revision.revision,
            redirectLimit: FetchPolicy.maximumRedirects + 1
        ))
        XCTAssertThrowsError(try FetchPolicy(
            context: fixture.context,
            expectedRevision: fixture.revision.revision,
            responseByteLimit: FetchPolicy.maximumResponseBytes + 1
        ))
        XCTAssertThrowsError(try FetchPolicy(
            context: fixture.context,
            expectedRevision: fixture.revision.revision,
            responseByteLimit: 0
        ))
        XCTAssertThrowsError(try fixture.fetchPolicy().validate(
            sourceID: fixture.otherSourceID,
            at: fixture.now
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testFailedRefreshObservationRetainsLastGoodRevisionAndTypedFailure() throws {
        let fixture = try CatalogFixture()
        let failure = CatalogFixture.failure(.transportFailure, domain: .transport)
        let observation = try CatalogObservation(
            sourceID: fixture.sourceID,
            lastGoodRevision: fixture.revision,
            freshness: .stale,
            lastFailure: failure
        )

        XCTAssertEqual(observation.lastGoodRevision, fixture.revision)
        XCTAssertEqual(observation.freshness, .stale)
        XCTAssertEqual(observation.lastFailure?.code, .transportFailure)
        XCTAssertThrowsError(try CatalogObservation(
            sourceID: fixture.sourceID,
            lastGoodRevision: nil,
            freshness: .current,
            lastFailure: nil
        ))
        XCTAssertThrowsError(try CatalogObservation(
            sourceID: fixture.sourceID,
            lastGoodRevision: fixture.revision,
            freshness: .stale,
            lastFailure: nil
        ))
    }

    func testRemovalReceiptRequiresRevisionAdvanceAndTombstoneRetention() throws {
        let fixture = try CatalogFixture()
        let receipt = try fixture.removalReceipt()
        XCTAssertEqual(receipt.sourceID, fixture.sourceID)
        XCTAssertEqual(receipt.previousRevision, fixture.revision.revision)
        XCTAssertEqual(receipt.removalRevision, fixture.revision.revision + 1)
        XCTAssertEqual(receipt.retainedInstalledAssociations, 2)
        XCTAssertEqual(receipt.retainedLeases, 1)
        XCTAssertTrue(receipt.sourceTombstonePreserved)

        XCTAssertThrowsError(try SourceRemovalReceipt(
            sourceID: fixture.sourceID,
            previousRevision: 7,
            removalRevision: 7,
            retainedInstalledAssociations: 0,
            retainedLeases: 0,
            releasedUnleasedCacheEntries: 0,
            sourceTombstonePreserved: true
        ))
        XCTAssertThrowsError(try SourceRemovalReceipt(
            sourceID: fixture.sourceID,
            previousRevision: 7,
            removalRevision: 8,
            retainedInstalledAssociations: 0,
            retainedLeases: 0,
            releasedUnleasedCacheEntries: 0,
            sourceTombstonePreserved: false
        ))
    }

    func testCatalogPortExternalFakeConformsAndExercisesEveryAcceptedMethod() async throws {
        let fixture = try CatalogFixture()
        let port: any CatalogPort = CatalogFake(fixture: fixture)
        let url = try XCTUnwrap(URL(string: "https://catalog.example/feed.json"))
        let input = SourceInput(url: url, context: fixture.context)

        XCTAssertEqual(try port.normalize(url), fixture.identity)
        let preview = try await port.preview(input)
        let added = try await port.add(fixture.candidate, consent: fixture.consent)
        let refreshed = try await port.refresh(fixture.sourceID, policy: fixture.fetchPolicy())
        let releases = try await port.releases(fixture.releaseQuery())
        XCTAssertEqual(preview, fixture.candidate)
        XCTAssertEqual(added, fixture.sourceID)
        XCTAssertEqual(refreshed, fixture.revision)
        XCTAssertEqual(releases, [try fixture.release()])
        let spec = try await port.select(fixture.releaseID, target: fixture.target())
        XCTAssertEqual(spec.releaseID, fixture.releaseID)
        let receipt = try await port.remove(fixture.sourceID, expectedRevision: fixture.revision.revision)
        XCTAssertEqual(receipt, try fixture.removalReceipt())

        requireSendable(CatalogPort.self)
        requireSendable(SourceURLIdentity.self)
        requireSendable(SourceInput.self)
        requireSendable(SourceCandidate.self)
        requireSendable(SourceConsent.self)
        requireSendable(CatalogRevision.self)
        requireSendable(CatalogObservation.self)
        requireSendable(SourceApplication.self)
        requireSendable(ReleaseQuery.self)
        requireSendable(ReleaseDescriptor.self)
        requireSendable(TargetCompatibility.self)
        requireSendable(FetchPolicy.self)
        requireSendable(SourceRemovalReceipt.self)
    }

    func testCancelledPortCallReturnsTypedFailureWithoutChangingCandidate() async throws {
        let fixture = try CatalogFixture()
        let port: any CatalogPort = CatalogFake(fixture: fixture)
        let input = SourceInput(url: fixture.identity.requestURL!, context: fixture.context)
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await port.preview(input)
                return nil as Failure?
            } catch let failure as Failure {
                return failure
            } catch {
                return nil as Failure?
            }
        }.value

        XCTAssertEqual(result?.code, .cancelled)
        XCTAssertEqual(fixture.candidate.revision, fixture.consent.candidateRevision)
    }

    func testRevisionAndSourceApplicationIdentityDoNotConflateEqualBundleIDs() throws {
        let fixture = try CatalogFixture()
        XCTAssertEqual(fixture.appKey.originalBundleID, fixture.otherAppKey.originalBundleID)
        XCTAssertNotEqual(fixture.appKey, fixture.otherAppKey)

        let foreignRevision = CatalogRevision(
            sourceID: fixture.otherSourceID,
            revision: fixture.revision.revision,
            sourceGeneration: fixture.sourceGeneration,
            corpusDigest: fixture.digest(71)
        )
        XCTAssertThrowsError(try SourceApplication(
            id: fixture.sourceAppID,
            key: fixture.appKey,
            revision: foreignRevision,
            name: CatalogText("Foreign")
        ))
    }

    func testPublicCatalogValuesAreNotCodableAndRedactUntrustedURLsAndText() throws {
        let fixture = try CatalogFixture()
        let secret = "private-token-012345"
        let input = SourceInput(
            url: try XCTUnwrap(URL(string: "https://catalog.example/feed?token=\(secret)")),
            context: fixture.context
        )
        let candidate = try SourceCandidate(
            id: fixture.candidate.id,
            revision: fixture.candidate.revision,
            requestIdentity: try SourceURLIdentity(normalizing: input.url),
            finalIdentity: try SourceURLIdentity(normalizing: input.url),
            redirects: [], schemaDigest: fixture.candidate.schemaDigest,
            declaredGroupID: fixture.candidate.declaredGroupID,
            validation: fixture.candidate.validation,
            context: fixture.context
        )
        let release = try fixture.release(url: input.url)
        let text = try CatalogText(secret)
        let values = [
            String(describing: input), String(reflecting: input),
            String(describing: candidate), String(reflecting: candidate),
            String(describing: release), String(reflecting: release),
            String(describing: text), String(reflecting: text)
        ]
        XCTAssertTrue(values.allSatisfy { !$0.contains(secret) })

        XCTAssertFalse(isCodable(SourceInput.self))
        XCTAssertFalse(isCodable(SourceURLIdentity.self))
        XCTAssertFalse(isCodable(SourceCandidate.self))
        XCTAssertFalse(isCodable(SourceConsent.self))
        XCTAssertFalse(isCodable(SourceApplication.self))
        XCTAssertFalse(isCodable(ReleaseQuery.self))
        XCTAssertFalse(isCodable(ReleaseDescriptor.self))
        XCTAssertFalse(isCodable(TargetCompatibility.self))
        XCTAssertFalse(isCodable(FetchPolicy.self))
        XCTAssertFalse(isCodable(CatalogObservation.self))
        XCTAssertFalse(isCodable(SourceRemovalReceipt.self))
    }
}

private struct CatalogFake: CatalogPort {
    let fixture: CatalogFixture

    func normalize(_ input: URL) throws -> SourceURLIdentity {
        try SourceURLIdentity(normalizing: input)
    }

    func preview(_ input: SourceInput) async throws -> SourceCandidate {
        await Task.yield()
        try input.context.validate(
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )
        guard try normalize(input.url) == fixture.identity else {
            throw CatalogFixture.failure(.invalidInput)
        }
        return fixture.candidate
    }

    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID {
        try consent.validate(
            for: candidate,
            currentScope: fixture.installationScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )
        return fixture.sourceID
    }

    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision {
        try policy.validate(sourceID: id, at: fixture.now)
        guard id == fixture.sourceID, policy.expectedRevision == fixture.revision.revision else {
            throw CatalogFixture.failure(.staleGeneration)
        }
        return fixture.revision
    }

    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] {
        try query.context.validate(
            currentScope: fixture.appScope,
            currentGenerations: fixture.generations,
            currentSourceGeneration: fixture.sourceGeneration,
            at: fixture.now
        )
        guard query.catalogRevision == fixture.revision else {
            throw CatalogFixture.failure(.staleGeneration)
        }
        return [try fixture.release()]
    }

    func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec {
        guard release == fixture.releaseID else { throw CatalogFixture.failure(.staleGeneration) }
        return try fixture.release().select(for: target, at: fixture.now)
    }

    func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt {
        guard id == fixture.sourceID, expectedRevision == fixture.revision.revision else {
            throw CatalogFixture.failure(.staleGeneration)
        }
        return try fixture.removalReceipt()
    }
}

private struct CatalogFixture {
    static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func failure(_ code: FailureCode, domain: FailureDomain = .application) -> Failure {
        Failure(classification: FailureClassification(
            domain: domain,
            code: code,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }

    let installationID: InstallationID
    let sourceID: SourceID
    let otherSourceID: SourceID
    let sourceAppID: SourceAppID
    let releaseID: ReleaseID
    let decisionID: DecisionID
    let operation: OperationIdentity
    let sourceGeneration: SourceGeneration
    let generations: ContextGenerations
    let installationScope: Scope
    let sourceScope: Scope
    let appKey: SourceApplicationKey
    let otherAppKey: SourceApplicationKey
    let appScope: Scope
    let otherSourceScope: Scope
    let context: CatalogRequestContext
    let sourceContext: CatalogRequestContext
    let catalogContext: CatalogRequestContext
    let now: MonotonicInstant
    let deadline: MonotonicDeadline
    let identity: SourceURLIdentity
    let revision: CatalogRevision
    let candidate: SourceCandidate
    let consent: SourceConsent
    let track: ReleaseTrackID
    let platform: ReleasePlatformID
    let osVersion: CatalogOSVersion
    let version: ReleaseVersion
    let build: ReleaseBuild
    let contentDigest: ArtifactContentDigest

    init() throws {
        func makeDigest(_ byte: UInt8) -> SHA256Digest {
            try! SHA256Digest(bytes: Data(repeating: byte, count: 32))
        }
        installationID = InstallationID(rawValue: Self.uuid(1))
        sourceID = SourceID(rawValue: Self.uuid(2))
        otherSourceID = SourceID(rawValue: Self.uuid(3))
        sourceAppID = SourceAppID(rawValue: Self.uuid(4))
        releaseID = ReleaseID(rawValue: Self.uuid(5))
        decisionID = DecisionID(rawValue: Self.uuid(6))
        operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(7)),
            attemptID: AttemptID(rawValue: Self.uuid(8))
        )
        sourceGeneration = SourceGeneration(rawValue: 9)
        generations = ContextGenerations()
        installationScope = try Scope(installationID: installationID)
        let sourceScope = try Scope(installationID: installationID, sourceID: sourceID)
        self.sourceScope = sourceScope
        appKey = SourceApplicationKey(
            sourceID: sourceID,
            originalBundleID: OriginalBundleID(rawValue: "com.example.synthetic")
        )
        otherAppKey = SourceApplicationKey(
            sourceID: otherSourceID,
            originalBundleID: OriginalBundleID(rawValue: "com.example.synthetic")
        )
        appScope = try Scope(
            installationID: installationID,
            appID: .catalog(appKey),
            sourceID: sourceID
        )
        otherSourceScope = try Scope(installationID: installationID, sourceID: otherSourceID)
        now = MonotonicInstant(uptimeNanoseconds: 100)
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 800))
        context = CatalogRequestContext(
            operation: operation,
            scope: installationScope,
            generations: generations,
            sourceGeneration: sourceGeneration,
            deadline: deadline
        )
        sourceContext = CatalogRequestContext(
            operation: operation,
            scope: sourceScope,
            generations: generations,
            sourceGeneration: sourceGeneration,
            deadline: deadline
        )
        catalogContext = CatalogRequestContext(
            operation: operation,
            scope: appScope,
            generations: generations,
            sourceGeneration: sourceGeneration,
            deadline: deadline
        )
        identity = try SourceURLIdentity(normalizing: URL(string: "https://catalog.example/feed.json")!)
        revision = CatalogRevision(
            sourceID: sourceID,
            revision: 7,
            sourceGeneration: sourceGeneration,
            corpusDigest: makeDigest(12)
        )
        candidate = try SourceCandidate(
            id: Self.uuid(13),
            revision: makeDigest(14),
            requestIdentity: identity,
            finalIdentity: identity,
            redirects: [],
            schemaDigest: makeDigest(15),
            declaredGroupID: try SourceGroupID("group-synthetic"),
            validation: SourceValidationReport(issues: []),
            context: context
        )
        consent = try SourceConsent(
            decisionID: decisionID,
            candidate: candidate,
            trustChoice: .metadataAndReleaseSelection,
            context: context,
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 700))
        )
        track = ReleaseTrackID(rawValue: "stable")
        platform = ReleasePlatformID(rawValue: "ios")
        osVersion = try CatalogOSVersion("17.0")
        version = ReleaseVersion(rawValue: "1.2.0")
        build = ReleaseBuild(rawValue: "42")
        contentDigest = ArtifactContentDigest(digest: makeDigest(16))
    }

    func digest(_ byte: UInt8) -> SHA256Digest {
        try! SHA256Digest(bytes: Data(repeating: byte, count: 32))
    }

    func context(attempt: UInt8) throws -> CatalogRequestContext {
        CatalogRequestContext(
            operation: OperationIdentity(
                operationID: operation.operationID,
                attemptID: AttemptID(rawValue: Self.uuid(attempt))
            ),
            scope: installationScope,
            generations: generations,
            sourceGeneration: sourceGeneration,
            deadline: deadline
        )
    }

    var otherScope: Scope { otherSourceScope }

    func application() throws -> SourceApplication {
        try SourceApplication(
            id: sourceAppID,
            key: appKey,
            revision: revision,
            name: CatalogText("Synthetic sample"),
            developer: CatalogText("Example developer"),
            subtitle: CatalogText("Synthetic catalog fixture"),
            localizedDescription: CatalogText("No account, device, or network is used."),
            websiteURL: URL(string: "https://developer.example/app"),
            permissions: [try CatalogPermission(identifier: CatalogText("camera"), explanation: CatalogText("Camera access"))],
            screenshots: [try CatalogArtwork(url: XCTUnwrap(URL(string: "https://images.example/screenshot.png")))],
            news: [try newsItem()],
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("15"), maximum: CatalogOSVersion("18"))
        )
    }

    func newsItem() throws -> CatalogNewsItem {
        try CatalogNewsItem(
            identifier: CatalogText("news-1"),
            title: CatalogText("Synthetic update"),
            body: CatalogText("Fixture only"),
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            link: URL(string: "https://catalog.example/news/1")
        )
    }

    func release(
        contentDigest: ArtifactContentDigest? = nil,
        includesDigest: Bool = true,
        url: URL? = nil,
        track: ReleaseTrackID? = nil,
        version: ReleaseVersion? = nil,
        build: ReleaseBuild?? = nil,
        platform: ReleasePlatformID? = nil
    ) throws -> ReleaseDescriptor {
        try ReleaseDescriptor(
            id: releaseID,
            sourceAppID: sourceAppID,
            sourceApplication: appKey,
            track: track ?? self.track,
            version: version ?? self.version,
            build: build ?? .some(self.build),
            platform: platform ?? self.platform,
            descriptorDigest: ArtifactDescriptorDigest(digest: digest(17)),
            catalogRevision: revision,
            artifactURL: url ?? URL(string: "https://cdn.example/demo.ipa?channel=stable")!,
            contentDigest: includesDigest ? (contentDigest ?? self.contentDigest) : nil,
            expectedByteCount: 8_192,
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("15"), maximum: CatalogOSVersion("17.4")),
            feedOrder: 0,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func releaseQuery(
        limit: UInt16 = ReleaseQuery.maximumResults,
        channel: ReleaseTrackID? = nil
    ) throws -> ReleaseQuery {
        try ReleaseQuery(
            sourceApplication: appKey,
            channel: channel ?? track,
            targetOS: osVersion,
            platform: platform,
            catalogRevision: revision,
            context: catalogContext,
            limit: limit
        )
    }

    func target(
        app: SourceApplicationKey? = nil,
        platform: ReleasePlatformID? = nil,
        os: CatalogOSVersion? = nil,
        revision: CatalogRevision? = nil,
        httpOriginConsent: HTTPOriginConsent? = nil
    ) throws -> TargetCompatibility {
        try TargetCompatibility(
            sourceApplication: app ?? appKey,
            operatingSystem: os ?? osVersion,
            platform: platform ?? self.platform,
            catalogRevision: revision ?? self.revision,
            context: catalogContext,
            download: DownloadIdentity(
                downloadID: DownloadID(rawValue: Self.uuid(18)),
                requestFingerprint: DownloadRequestFingerprint(digest: digest(19))
            ),
            httpOriginConsent: httpOriginConsent
        )
    }

    func fetchPolicy(expectedRevision: UInt64? = nil) throws -> FetchPolicy {
        try FetchPolicy(context: sourceContext, expectedRevision: expectedRevision ?? revision.revision)
    }

    func removalReceipt() throws -> SourceRemovalReceipt {
        try SourceRemovalReceipt(
            sourceID: sourceID,
            previousRevision: revision.revision,
            removalRevision: revision.revision + 1,
            retainedInstalledAssociations: 2,
            retainedLeases: 1,
            releasedUnleasedCacheEntries: 3,
            sourceTombstonePreserved: true
        )
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private func isCodable<T>(_ type: T.Type) -> Bool {
    type is any Codable.Type
}
