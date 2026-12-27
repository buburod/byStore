@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0006Tests: XCTestCase {
    func testIndependentFetchesOverlapAndPersistExactPerSourceOutcomes() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let broken = try await fixture.admit(first.repo, URLString: "https://broken.example/feed?sentinel=private-refresh")
        let working = try await fixture.admit(first.repo, URLString: "https://working.example/feed")
        let badRequest = try await fixture.request(for: broken)
        let goodRequest = try await fixture.request(for: working)
        let arrivals = expectation(description: "Both catalog transports start before either completes")
        arrivals.expectedFulfillmentCount = 2
        let admitted = RefreshFetchGate()
        let releaseFailure = RefreshFetchGate()
        let goodCommitted = expectation(description: "The second request commits before the first completes")
        let workflow = fixture.workflow(first.repo, afterMerge: { goodCommitted.fulfill() }) { query in
            arrivals.fulfill()
            await admitted.wait()
            if query.input.context.scope.sourceID == broken.id {
                await releaseFailure.wait()
                return .feed(.init(data: Data("{\"private-refresh-value\":".utf8), finalURL: query.input.url))
            }
            return .feed(.init(data: try fixture.feed(version: "2.0.0"), finalURL: query.input.url, validators: fixture.validators))
        }
        let task = Task { try await workflow.refresh([badRequest, goodRequest]) }
        await fulfillment(of: [arrivals], timeout: 10)
        await admitted.release()
        await fulfillment(of: [goodCommitted], timeout: 10)
        await releaseFailure.release()
        let results = try await task.value
        XCTAssertEqual(results.map(\.sourceID), [broken.id, working.id])
        let bad = try XCTUnwrap(results.first)
        let good = try XCTUnwrap(results.last)
        assertFailure(bad, .invalidInput, lastGood: broken.lastGood)
        XCTAssertEqual(bad.receipt?.disposition, .committed)
        XCTAssertEqual(bad.attemptedBatchID, badRequest.policy.context.operation.requestID?.rawValue)
        let updated = try assertUpdated(good, revision: 2)
        XCTAssertEqual(bad.receipt?.expectedRevision, good.receipt?.resultingRevision)
        XCTAssertNotEqual(updated.corpusDigest, working.lastGood?.corpusDigest)
        try await first.store.close()

        let reopened = try await fixture.open()
        let badStored = try await fixture.source(broken.id, in: reopened.repo)
        let goodStored = try await fixture.source(working.id, in: reopened.repo)
        XCTAssertEqual(badStored.lastGood, broken.lastGood)
        XCTAssertEqual(badStored.applications, broken.applications)
        XCTAssertEqual(badStored.releases, broken.releases)
        XCTAssertEqual(badStored.lastFailure?.code, .invalidInput)
        XCTAssertEqual(goodStored.lastGood, updated)
        XCTAssertNil(goodStored.lastFailure)
        try await reopened.store.close()
    }

    func testRefreshKeepsReusedAndRetiredIdentitiesAndExactFrozenSelection() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.admit(first.repo, URLString: "https://stable.example/feed",
            payload: fixture.feed(bundles: [RefreshFixture.primary, RefreshFixture.secondary]))
        let oldQuery = try fixture.query(source, bundle: RefreshFixture.primary)
        let oldRelease = try await first.repo.releaseHistory(oldQuery)
        let selected = try XCTUnwrap(oldRelease.first)
        let removedQuery = try fixture.query(source, bundle: RefreshFixture.secondary)
        let removedRead = try await first.repo.application(removedQuery.sourceApplication, context: removedQuery.context)
        let removed = try XCTUnwrap(removedRead)
        let target = try TargetCompatibility(sourceApplication: oldQuery.sourceApplication, operatingSystem: oldQuery.targetOS,
            platform: oldQuery.platform, catalogRevision: oldQuery.catalogRevision, context: oldQuery.context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: oldQuery.catalogRevision.corpusDigest)))
        _ = try await first.repo.select(selected.id, target: target, expected: first.repo.revision(deadline: fixture.deadline), batchID: UUID())

        let corrected = try fixture.feed(versions: ["1.0.0", "2.0.0"], notes: "Updated catalog notes")
        let refresh = fixture.workflow(first.repo) { query in
            .feed(.init(data: corrected, finalURL: query.input.url))
        }
        let result = try await refresh.refresh([fixture.request(for: source)])
        _ = try assertUpdated(XCTUnwrap(result.first), revision: 2)
        let current = try await fixture.source(source.id, in: first.repo)
        let currentQuery = try fixture.query(current, bundle: RefreshFixture.primary)
        let currentHistory = try await first.repo.releaseHistory(currentQuery)
        XCTAssertEqual(currentHistory.map(\.key.version.rawValue).sorted(), ["1.0.0", "2.0.0"])
        let same = try XCTUnwrap(currentHistory.first(where: { $0.key == selected.key }))
        XCTAssertEqual(same.id, selected.id)
        XCTAssertEqual(same.sourceAppID, selected.sourceAppID)
        XCTAssertEqual(same.notes?.value, "Updated catalog notes")
        let invisible = try await first.repo.application(removed.key, context: removedQuery.context)
        XCTAssertNil(invisible)
        let storedSelection = try await first.repo.historicalSelection(operation: oldQuery.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(storedSelection, selected)
        try await first.store.close()

        let reopened = try await fixture.open()
        let returned = fixture.workflow(reopened.repo) { query in
            .feed(.init(data: try fixture.feed(bundles: [RefreshFixture.primary, RefreshFixture.secondary]), finalURL: query.input.url))
        }
        let again = try await returned.refresh([fixture.request(for: current)])
        _ = try assertUpdated(XCTUnwrap(again.first), revision: 3)
        let recovered = try await reopened.repo.application(removed.key, context: removedQuery.context)
        XCTAssertEqual(recovered?.id, removed.id)
        let preserved = try await reopened.repo.historicalSelection(operation: oldQuery.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(preserved, selected)
        try await reopened.store.close()
    }

    func test304ChecksExactValidatorsAndClearsFailureWithoutRewritingCorpus() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://stable.example/feed")
        let failure = fixture.workflow(opened.repo) { _ in
            throw RefreshFixtureError.synthetic("private-refresh-dependent endpoint")
        }
        let prior = try await failure.refresh([fixture.request(for: source)])
        assertFailure(try XCTUnwrap(prior.first), .transportFailure, lastGood: source.lastGood)
        let stale = try await fixture.source(source.id, in: opened.repo)
        XCTAssertNotNil(stale.lastFailure)
        XCTAssertEqual(stale.revision, 2)

        let refresh = fixture.workflow(opened.repo) { query in
            XCTAssertEqual(query.validators, fixture.validators)
            XCTAssertFalse(query.policy.responseCachingDisabled)
            XCTAssertEqual(query.approvedFinalIdentity, source.finalIdentity)
            XCTAssertEqual(String(reflecting: query), "SourceRefreshFetchRequest(<redacted>)")
            return .notModified(finalURL: query.input.url)
        }
        let current = try await refresh.refresh([fixture.request(for: stale)])
        let record = try XCTUnwrap(current.first)
        guard case .unchanged(let retained) = record.outcome else { return XCTFail("Expected exact retained corpus") }
        XCTAssertEqual(retained, source.lastGood)
        XCTAssertEqual(record.receipt?.disposition, .committed)
        let stored = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(stored.revision, 3)
        XCTAssertEqual(stored.lastGood, source.lastGood)
        XCTAssertEqual(stored.validators, source.validators)
        XCTAssertEqual(stored.releases, source.releases)
        XCTAssertNil(stored.lastFailure)

        let repeated = try await refresh.refresh([fixture.request(for: stored)])
        let result = try XCTUnwrap(repeated.first)
        guard case .unchanged(let stillRetained) = result.outcome else { return XCTFail("Expected unchanged corpus") }
        XCTAssertEqual(stillRetained, retained)
        XCTAssertNil(result.receipt)
        let noRewrite = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(noRewrite, stored)
        try await opened.store.close()
    }

    func testUnsolicited304AndCacheBypassFollowExactFrozenSettings() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://stable.example/feed")
        let answer304 = fixture.workflow(opened.repo) { query in
            XCTAssertNil(query.validators)
            XCTAssertTrue(query.policy.responseCachingDisabled)
            return .notModified(finalURL: query.input.url)
        }
        let rejected = try await answer304.refresh([fixture.request(for: source, bypass: true)])
        assertFailure(try XCTUnwrap(rejected.first), .invalidInput, lastGood: source.lastGood)
        let stale = try await fixture.source(source.id, in: opened.repo)
        let full = fixture.workflow(opened.repo) { query in
            XCTAssertNil(query.validators)
            return .feed(.init(data: try fixture.feed(version: "3.0.0"), finalURL: query.input.url,
                              validators: fixture.validators))
        }
        let fresh = try await full.refresh([fixture.request(for: stale, bypass: true)])
        _ = try assertUpdated(XCTUnwrap(fresh.first), revision: 3)
        let bypassed = try await fixture.source(source.id, in: opened.repo)
        XCTAssertNil(bypassed.validators)
        let noCache = fixture.workflow(opened.repo) { query in
            XCTAssertNil(query.validators)
            XCTAssertFalse(query.policy.responseCachingDisabled)
            return .notModified(finalURL: query.input.url)
        }
        let invalid = try await noCache.refresh([fixture.request(for: bypassed)])
        assertFailure(try XCTUnwrap(invalid.first), .invalidInput, lastGood: bypassed.lastGood)
        try await opened.store.close()
    }

    func testRedirectedSourceRefreshesWithoutSendingValidatorsToAnotherURL() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://redirect.example/feed",
            final: "https://mirror.example/feed")
        let refresh = fixture.workflow(opened.repo) { query in
            XCTAssertNil(query.validators)
            XCTAssertEqual(query.approvedFinalIdentity, source.finalIdentity)
            let final = try XCTUnwrap(source.finalIdentity.requestURL)
            let hop = try SourceRedirectEvidence(from: SourceURLIdentity(normalizing: query.input.url),
                to: source.finalIdentity, statusCode: 302)
            return .feed(.init(data: try fixture.feed(version: "2.1.0"), finalURL: final, redirects: [hop]))
        }
        let accepted = try await refresh.refresh([fixture.request(for: source)])
        _ = try assertUpdated(XCTUnwrap(accepted.first), revision: 2)
        let current = try await fixture.source(source.id, in: opened.repo)
        let altered = fixture.workflow(opened.repo) { query in
            let foreign = try XCTUnwrap(URL(string: "https://foreign.example/private-refresh"))
            let hop = try SourceRedirectEvidence(from: SourceURLIdentity(normalizing: query.input.url),
                to: SourceURLIdentity(normalizing: foreign), statusCode: 302)
            return .feed(.init(data: try fixture.feed(version: "99.0.0"), finalURL: foreign, redirects: [hop]))
        }
        let rejected = try await altered.refresh([fixture.request(for: current)])
        assertFailure(try XCTUnwrap(rejected.first), .conflictingIdentity, lastGood: current.lastGood)
        let retained = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(retained.finalIdentity, current.finalIdentity)
        XCTAssertEqual(retained.lastGood, current.lastGood)
        try await opened.store.close()
    }

    func testMalformedGroupAndOverLimitFeedsPreserveLastGoodAndRedactActualErrors() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/private-refresh")
        let group = fixture.workflow(opened.repo) { query in
            .feed(.init(data: try fixture.feed(group: "private-refresh-foreign"), finalURL: query.input.url))
        }
        let rejected = try await group.refresh([fixture.request(for: source)])
        assertFailure(try XCTUnwrap(rejected.first), .conflictingIdentity, lastGood: source.lastGood)
        let stale = try await fixture.source(source.id, in: opened.repo)
        let size = fixture.workflow(opened.repo) { query in
            .feed(.init(data: Data(repeating: 65, count: Int(query.policy.responseByteLimit) + 1),
                        finalURL: query.input.url))
        }
        let bounded = try await size.refresh([fixture.request(for: stale, byteLimit: 256)])
        assertFailure(try XCTUnwrap(bounded.first), .invalidInput, lastGood: source.lastGood)
        let current = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(current.lastGood, source.lastGood)
        XCTAssertEqual(current.applications, source.applications)
        XCTAssertEqual(current.lastFailure?.code, .invalidInput)
        try await opened.store.close()
    }

    func testStaleScopesAndDuplicateRequestsCannotEnterTransport() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/private-refresh")
        let valid = try await fixture.request(for: source)
        let workflow = fixture.workflow(opened.repo) { _ in
            XCTFail("Stale or duplicate work must stop before transport")
            throw RefreshFixtureError.synthetic("private-refresh unexpected transport")
        }
        do {
            _ = try await workflow.refresh([])
            XCTFail("Empty source refresh reported success")
        } catch {
            assertPrivateFailure(error, code: .unavailable)
        }
        do {
            _ = try await workflow.refresh([valid, valid])
            XCTFail("Duplicate source admitted")
        } catch {
            assertPrivateFailure(error, code: .duplicateIdentity)
        }
        let otherSource = SourceID(UUID())
        let unrelated = try await fixture.configuration(sourceID: otherSource)
        XCTAssertThrowsError(try SourceRefreshRequest(policy: valid.policy, configuration: unrelated)) {
            self.assertPrivateFailure($0, code: .staleGeneration)
        }
        let outdated = try await fixture.request(for: source, expectedRevision: source.revision + 1)
        let results = try await workflow.refresh([outdated])
        assertFailure(try XCTUnwrap(results.first), .staleGeneration, lastGood: nil)
        let current = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(current, source)
        try await opened.store.close()
    }

    func testCancelledOrExpiredTransportDoesNotRecordOrReplaceLastGood() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/feed")
        let request = try await fixture.request(for: source)
        let cancelled = fixture.workflow(opened.repo) { query in
            withUnsafeCurrentTask { $0?.cancel() }
            return .feed(.init(data: try fixture.feed(version: "10.0.0"), finalURL: query.input.url))
        }
        let first = try await cancelled.refresh([request])
        let failure = try XCTUnwrap(first.first)
        assertFailure(failure, .cancelled, lastGood: source.lastGood)
        XCTAssertNil(failure.attemptedBatchID)
        let expired = fixture.workflow(opened.repo) { query in
            fixture.clock.expire(at: query.policy.context.deadline.instant)
            return .feed(.init(data: try fixture.feed(version: "10.0.0"), finalURL: query.input.url))
        }
        let second = try await expired.refresh([request])
        let expiry = try XCTUnwrap(second.first)
        assertFailure(expiry, .deadlineExceeded, lastGood: source.lastGood)
        XCTAssertNil(expiry.attemptedBatchID)
        fixture.clock.reset()
        let retained = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(retained, source)
        try await opened.store.close()
    }

    func testLateFetchCannotOverwriteCurrentSourceOrRecordAgainstIt() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/feed")
        let delayed = try await fixture.request(for: source)
        let intervening = try await fixture.request(for: source)
        let workflow = fixture.workflow(opened.repo) { query in
            let failure = FailureClassification(domain: .transport, code: .transportFailure, phase: .acquiring,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead)
            let revision = try await opened.repo.revision(deadline: fixture.deadline)
            let receipt = try await opened.repo.recordFailure(failure, policy: intervening.policy,
                expected: revision, batchID: intervening.policy.context.operation.requestID?.rawValue ?? intervening.policy.context.operation.attemptID.rawValue)
            XCTAssertEqual(receipt.disposition, .committed)
            return .feed(.init(data: try fixture.feed(version: "10.0.0"), finalURL: query.input.url))
        }
        let results = try await workflow.refresh([delayed])
        let failure = try XCTUnwrap(results.first)
        assertFailure(failure, .staleGeneration, lastGood: source.lastGood)
        XCTAssertNil(failure.attemptedBatchID)
        let current = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(current.revision, 2)
        XCTAssertEqual(current.lastFailure?.code, .transportFailure)
        XCTAssertEqual(current.lastGood, source.lastGood)
        try await opened.store.close()
    }

    func testUnknownWritesKeepExactAttemptAndSecondaryFailureKeepsPrimaryError() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/feed")
        let workflow = fixture.workflow(opened.repo) { query in
            .feed(.init(data: try fixture.feed(version: "2.0.0"), finalURL: query.input.url))
        }
        let request = try await fixture.request(for: source)
        await opened.store.armFaultForTesting(.unknownBeforeSave)
        let unknown = try await workflow.refresh([request])
        let result = try XCTUnwrap(unknown.first)
        assertFailure(result, .unknownOutcome, lastGood: source.lastGood)
        XCTAssertEqual(result.receipt?.certainty, .unknown)
        XCTAssertEqual(result.attemptedBatchID, request.policy.context.operation.requestID?.rawValue)
        XCTAssertEqual(result.operation, request.policy.context.operation)
        XCTAssertEqual(result.receipt?.batchID, result.attemptedBatchID)
        let after = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(after, source)

        let malformed = fixture.workflow(opened.repo) { query in
            .feed(.init(data: Data("private-refresh malformed".utf8), finalURL: query.input.url))
        }
        let otherRequest = try await fixture.request(for: after)
        await opened.store.armFaultForTesting(.unknownBeforeSave)
        let both = try await malformed.refresh([otherRequest])
        let secondary = try XCTUnwrap(both.first)
        assertFailure(secondary, .invalidInput, lastGood: source.lastGood)
        XCTAssertEqual(secondary.recordingFailure?.code, .unknownOutcome)
        XCTAssertEqual(secondary.receipt?.certainty, .unknown)
        XCTAssertEqual(secondary.attemptedBatchID, otherRequest.policy.context.operation.requestID?.rawValue)
        let unchanged = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(unchanged, source)
        try await opened.store.close()
    }

    func testNewBlockedSourceStopsBeforeTransportAndKeepsExistingCorpus() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://blocked.example/private-refresh")
        let feed = try SourceDiscoveryFeed(version: 1, recommended: [], blocked: [
            SourceDiscoveryEntry(identifier: "fixture-blocked", sourceURL: source.originalURL)
        ])
        let scope = try Scope(installationID: fixture.installation)
        let registry = try await opened.repo.revision(deadline: fixture.deadline)
        let deny = try await opened.repo.commitDiscovery(feed, replacing: registry, context: fixture.context(scope), batchID: UUID())
        XCTAssertEqual(deny.disposition, .committed)
        let workflow = fixture.workflow(opened.repo) { _ in
            XCTFail("Blocked source entered transport")
            throw RefreshFixtureError.synthetic("private-refresh unexpected transport")
        }
        let rejected = try await workflow.refresh([fixture.request(for: source)])
        assertFailure(try XCTUnwrap(rejected.first), .userRejected, lastGood: source.lastGood)
        let retained = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(retained.lastGood, source.lastGood)
        XCTAssertEqual(retained.lastFailure?.code, .userRejected)
        try await opened.store.close()
    }

    func test304FromUnapprovedFinalURLCannotReuseValidatedCorpus() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/feed")
        let workflow = fixture.workflow(opened.repo) { query in
            XCTAssertEqual(query.validators, fixture.validators)
            return .notModified(finalURL: try XCTUnwrap(URL(string: "https://foreign.example/private-refresh")))
        }
        let rejected = try await workflow.refresh([fixture.request(for: source)])
        assertFailure(try XCTUnwrap(rejected.first), .invalidInput, lastGood: source.lastGood)
        let retained = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(retained.lastGood, source.lastGood)
        XCTAssertEqual(retained.lastFailure?.code, .invalidInput)
        try await opened.store.close()
    }

    func testCancellationAfterRealMergePreservesReceiptAndOptionalRequestIdentity() async throws {
        let fixture = try RefreshFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.admit(opened.repo, URLString: "https://catalog.example/feed")
        let request = try await fixture.request(for: source, hasRequestID: false)
        let workflow = SourceRefreshAndPerSourceErrors(installation: fixture.installation, clock: fixture.clock,
            observe: { try await opened.repo.refreshBaseline($0) },
            fetch: { .feed(.init(data: try fixture.feed(version: "2.0.0"), finalURL: $0.input.url)) },
            merge: { corpus, policy, expected, batch in
                let committed = try await opened.repo.mergeRefresh(corpus, policy: policy, expected: expected, batchID: batch)
                withUnsafeCurrentTask { $0?.cancel() }
                return committed
            },
            confirm: { try await opened.repo.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await opened.repo.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        let task = Task { try await workflow.refresh([request]) }
        let reported = try await task.value
        let result = try XCTUnwrap(reported.first)
        let stored = try await fixture.source(source.id, in: opened.repo)
        XCTAssertEqual(stored.revision, 2)
        XCTAssertNotEqual(stored.lastGood, source.lastGood)
        XCTAssertNil(request.policy.context.operation.requestID)
        XCTAssertEqual(result.attemptedBatchID, request.policy.context.operation.attemptID.rawValue)
        XCTAssertEqual(result.receipt?.disposition, .committed)
        guard case .failed(let interruption, let retained) = result.outcome else {
            return XCTFail("Cancelled observation must retain the confirmed effect")
        }
        XCTAssertEqual(interruption.code, .cancelled)
        XCTAssertEqual(interruption.effectCertainty, .confirmed)
        XCTAssertEqual(interruption.recoveryAction, .reconcileEffect)
        XCTAssertEqual(retained, stored.lastGood)
        try await opened.store.close()
    }

    @discardableResult
    private func assertUpdated(_ result: SourceRefreshResult, revision: UInt64,
                               file: StaticString = #filePath, line: UInt = #line) throws -> CatalogRevision {
        guard case .updated(let published) = result.outcome else {
            XCTFail("Expected confirmed catalog publication", file: file, line: line)
            throw RefreshFixtureError.synthetic("catalog not updated")
        }
        XCTAssertEqual(result.receipt?.disposition, .committed, file: file, line: line)
        XCTAssertEqual(published.revision, revision, file: file, line: line)
        return published
    }

    private func assertFailure(_ result: SourceRefreshResult, _ code: FailureCode, lastGood: CatalogRevision?,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let failure, let retained) = result.outcome else {
            return XCTFail("Expected source failure", file: file, line: line)
        }
        XCTAssertEqual(retained, lastGood, file: file, line: line)
        assertPrivateFailure(failure, code: code, file: file, line: line)
        XCTAssertEqual(failure.operationID, result.operation.operationID, file: file, line: line)
        XCTAssertFalse(String(reflecting: result).contains("private-refresh"), file: file, line: line)
    }

    private func assertPrivateFailure(_ error: any Error, code: FailureCode, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        XCTAssertFalse(String(describing: error).contains("private-refresh"), file: file, line: line)
        XCTAssertFalse(String(reflecting: error).contains("private-refresh"), file: file, line: line)
    }
}

private struct RefreshFixture: Sendable {
    static let primary = "org.example.primary"
    static let secondary = "org.example.secondary"
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let root: URL
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))
    let clock = SourceRefreshClock()
    let validators: CatalogHTTPValidators

    init() throws {
        validators = try CatalogHTTPValidators(entityTag: "\"private-refresh-tag\"")
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0006-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion, minimumReadableVersion: 1)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open() async throws -> (store: PrivateStore, repo: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw RefreshFixtureError.synthetic("fixture store") }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: RefreshFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return (store, try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts, clock: clock))
    }

    func context(_ scope: Scope, generation: SourceGeneration = .init(rawValue: 1),
                 hasRequestID: Bool = true) -> CatalogRequestContext {
        .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: hasRequestID ? .init(UUID()) : nil),
            scope: scope, generations: .init(), sourceGeneration: generation, deadline: deadline)
    }

    func feed(version: String = "1.0.0", bundles: [String] = [primary], group: String? = nil) throws -> Data {
        try feed(versions: [version], bundles: bundles, group: group)
    }

    func feed(versions: [String], bundles: [String] = [primary], group: String? = nil, notes: String = "Fixture release") throws -> Data {
        let apps: [[String: Any]] = bundles.map { bundle in
            ["name": "Fixture", "bundleIdentifier": bundle, "developerName": "Fixture developer",
             "localizedDescription": "Fixture summary", "iconURL": "https://assets.example/icon.png",
             "versions": versions.map { version -> [String: Any] in
                 ["version": version, "date": "2025-01-03", "size": 20,
                  "downloadURL": "https://assets.example/\(bundle)/\(version).ipa", "localizedDescription": notes]
             }]
        }
        var body: [String: Any] = ["name": "Synthetic catalog", "apps": apps]
        if let group { body["identifier"] = group }
        return try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    }

    func admit(_ repo: CatalogRepository, URLString location: String, final: String? = nil,
               payload: Data? = nil) async throws -> CatalogSourceRecord {
        let input = try SourceInput(url: XCTUnwrap(URL(string: location)), context: context(Scope(installationID: installation)))
        let data = try payload ?? feed()
        let workflow = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repo.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in
                guard let final else { return SourceFeedResponse(data: data, finalURL: input.url, validators: self.validators) }
                let destination = try XCTUnwrap(URL(string: final))
                let hop = try SourceRedirectEvidence(from: SourceURLIdentity(normalizing: input.url),
                    to: SourceURLIdentity(normalizing: destination), statusCode: 302)
                return SourceFeedResponse(data: data, finalURL: destination, redirects: [hop], validators: self.validators)
            }, publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repo.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let addition = try await workflow.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: addition.candidate,
            trustChoice: .metadataAndReleaseSelection, context: input.context, expiresAt: deadline)
        let result = try await workflow.add(addition, consent: consent, batchID: UUID())
        return try await source(XCTUnwrap(result.admittedSourceID), in: repo)
    }

    func source(_ id: SourceID, in repo: CatalogRepository) async throws -> CatalogSourceRecord {
        let value = try await repo.source(id, deadline: deadline)
        return try XCTUnwrap(value)
    }

    func workflow(_ repo: CatalogRepository, afterMerge: @escaping @Sendable () -> Void = {},
                  fetch: @escaping SourceRefreshAndPerSourceErrors.Fetch) -> SourceRefreshAndPerSourceErrors {
        SourceRefreshAndPerSourceErrors(installation: installation, clock: clock,
            observe: { try await repo.refreshBaseline($0) }, fetch: fetch,
            merge: { corpus, policy, expected, batch in
                let committed = try await repo.mergeRefresh(corpus, policy: policy, expected: expected, batchID: batch)
                afterMerge()
                return committed
            },
            confirm: { try await repo.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await repo.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
    }

    func query(_ source: CatalogSourceRecord, bundle: String) throws -> ReleaseQuery {
        let app = try XCTUnwrap(source.applications.first(where: { $0.originalBundleID.rawValue == bundle }))
        let scope = try Scope(installationID: installation, appID: .catalog(app), sourceID: source.id)
        return try .init(sourceApplication: app, targetOS: CatalogOSVersion("15.0"), platform: .init("ios"),
            catalogRevision: XCTUnwrap(source.lastGood), context: context(scope, generation: source.generation))
    }

    func request(for source: CatalogSourceRecord, bypass: Bool = false, byteLimit: UInt64 = FetchPolicy.maximumResponseBytes,
                 expectedRevision: UInt64? = nil, hasRequestID: Bool = true) async throws -> SourceRefreshRequest {
        let scope = try Scope(installationID: installation, sourceID: source.id)
        let policy = try FetchPolicy(context: context(scope, generation: source.generation, hasRequestID: hasRequestID),
            expectedRevision: expectedRevision ?? source.revision, responseByteLimit: byteLimit, responseCachingDisabled: bypass)
        return try .init(policy: policy, configuration: await configuration(sourceID: source.id, bypass: bypass))
    }

    func configuration(sourceID: SourceID, bypass: Bool = false) async throws -> M09ResolvedSourceConfiguration {
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: sourceID))
        let revision = ConfigurationRevision(rawValue: 3)
        let global = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: globalScope, settings: [])
        let flag = try ConfigurationSetting(identity: .init(id: SettingID(M09Settings.set088), scope: sourceScope),
            value: .init(boolean: bypass), businessOwner: .sourcesAndCatalog)
        let scoped = try ConfigSnapshot(id: .init(scope: sourceScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: sourceScope, settings: [flag])
        let port = RefreshConfiguration(snapshots: [globalScope: global, sourceScope: scoped],
            schema: try M09Settings.configurationSchema())
        let globalValues = try await M09Settings.loadGlobalConfiguration(from: port,
            expectedScope: globalScope, expectedRevision: revision)
        let sourceValues = try await M09Settings.loadSourceOverrides(from: port,
            expectedScope: sourceScope, expectedRevision: revision)
        return try .init(global: globalValues, source: sourceValues)
    }
}

private actor RefreshFetchGate {
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        for observer in waiting { observer.resume() }
        waiting.removeAll()
    }
}

private final class SourceRefreshClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire(at instant: MonotonicInstant) { lock.withLock { self.instant = instant } }
    func reset() { lock.withLock { instant = .init(uptimeNanoseconds: 10) } }
}

private struct RefreshConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope], schema.validateSnapshot(snapshot).isEmpty else {
            throw RefreshFixtureError.synthetic("fixture scope")
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw RefreshFixtureError.synthetic("read-only configuration fixture")
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        throw RefreshFixtureError.synthetic("read-only configuration fixture")
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw RefreshFixtureError.synthetic("read-only configuration fixture")
    }
}

private struct RefreshFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw RefreshFixtureError.synthetic("fixture file")
    }
}

private enum RefreshFixtureError: Error { case synthetic(String) }
