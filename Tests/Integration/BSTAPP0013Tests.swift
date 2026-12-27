import Combine
import Foundation
import XCTest
import ByStoreDomain
@testable import ByStore

@MainActor
final class BSTAPP0013Tests: XCTestCase {
    func testEveryPinnedDestinationRequiresApprovalAndOpensItsExactURLOnce() throws {
        let expected: [SupportDestination: String] = [
            .website: "https://sidestore.io",
            .pairingHelp: "https://docs.sidestore.io/docs/advanced/pairing-file",
            .errorCodes: "https://docs.sidestore.io/docs/troubleshooting/error-codes",
            .project: "https://github.com/SideStore",
            .patreon: "https://www.patreon.com/SideStoreIO",
            .twitter: "https://twitter.com/sidestoreio",
            .instagram: "https://instagram.com/sidestore.io",
            .issues: "https://github.com/SideStore/SideStore/issues",
            .discord: "https://discord.gg/sidestore-949183273383395328",
        ]
        XCTAssertEqual(Set(expected.keys).union([.email]), Set(SupportDestination.allCases))
        let model = makeModel()
        let browser = SupportBrowserProbe()
        for (index, destination) in SupportDestination.allCases.filter({ $0 != .email }).enumerated() {
            let review = try model.prepare(destination)
            XCTAssertEqual(review.request.generations, ContextGenerations())
            XCTAssertEqual(browser.urls.count, index)
            try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
            XCTAssertEqual(browser.urls.last?.absoluteString, expected[destination])
            XCTAssertEqual(browser.urls.count, index + 1)
            assertFailure(.staleGeneration) {
                try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
            }
            browser.complete(true)
        }
        XCTAssertEqual(browser.urls.count, expected.count)
        XCTAssertNil(model.failure)
    }

    func testRejectAndWrongAttemptNeverAuthorizeAnOpen() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.discord)
        let foreign = DeterministicTestIdentifiers(namespace: 13)
        let answer = DecisionAnswer(requestID: review.id, operationID: review.request.operationID,
                                    attemptID: foreign.attempt(), generations: review.request.generations, choice: .approve)
        assertFailure(.staleGeneration) {
            try model.answer(answer, canComposeMail: { false }, open: browser.open)
        }
        let wrongGeneration = DecisionAnswer(requestID: review.id, operationID: review.request.operationID,
            attemptID: review.request.attemptID, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            choice: .approve)
        assertFailure(.staleGeneration) {
            try model.answer(wrongGeneration, canComposeMail: { false }, open: browser.open)
        }
        let malformed = DecisionAnswer(requestID: review.id, operationID: review.request.operationID,
            attemptID: review.request.attemptID, generations: review.request.generations, choice: .retry)
        assertFailure(.invalidInput) {
            try model.answer(malformed, canComposeMail: { false }, open: browser.open)
        }
        XCTAssertEqual(model.review?.id, review.id)
        try model.answer(review.answer(.reject), canComposeMail: { false }, open: browser.open)
        XCTAssertTrue(browser.urls.isEmpty)
        XCTAssertNil(model.review)
        XCTAssertNil(model.mail)
    }

    func testInactiveAndRecreatedPresentationCannotReuseApproval() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let oldReview = try model.prepare(.patreon)
        model.setForeground(false)
        assertFailure(.staleGeneration) { _ = try model.prepare(.patreon) }
        model.setForeground(true)
        let currentReview = try model.prepare(.issues)
        assertFailure(.staleGeneration) {
            try model.answer(oldReview.answer(.approve), canComposeMail: { false }, open: browser.open)
        }
        XCTAssertEqual(model.review?.id, currentReview.id)
        let otherScene = makeModel()
        assertFailure(.staleGeneration) {
            try otherScene.answer(currentReview.answer(.approve), canComposeMail: { false }, open: browser.open)
        }
        model.leave()
        assertFailure(.staleGeneration) {
            try model.answer(currentReview.answer(.approve), canComposeMail: { false }, open: browser.open)
        }
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testDeadlineAtExactBoundaryConsumesExpiredReviewWithoutDispatch() throws {
        let clock = SupportTestClock()
        let model = makeModel(clock: clock)
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.issues)
        clock.advance(to: review.request.deadline.instant)
        assertFailure(.deadlineExceeded) {
            try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
        }
        XCTAssertNil(model.review)
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testBrowserRefusalAndLateDuplicateCompletionDoNotAffectNewReview() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let first = try model.prepare(.issues)
        try model.answer(first.answer(.approve), canComposeMail: { false }, open: browser.open)
        assertFailure(.unavailable) { _ = try model.prepare(.discord) }
        let firstCompletion = try XCTUnwrap(browser.completion)
        browser.complete(false)
        XCTAssertEqual(model.failure?.code, .unavailable)
        XCTAssertEqual(model.failure?.operationID, first.request.operationID)
        let second = try model.prepare(.discord)
        try model.answer(second.answer(.approve), canComposeMail: { false }, open: browser.open)
        firstCompletion(false)
        XCTAssertNil(model.failure)
        browser.complete(true)
        XCTAssertNil(model.failure)
        XCTAssertEqual(browser.urls.count, 2)
    }

    func testDispatchedBrowserHandoffSurvivesNavigationAndIsSceneLocal() throws {
        let scene = makeModel()
        let otherScene = makeModel()
        let browser = SupportBrowserProbe()
        let review = try scene.prepare(.issues)
        try scene.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)

        scene.leave()
        XCTAssertEqual(scene.handoff, .openingBrowser)
        XCTAssertNil(otherScene.handoff)
        scene.setForeground(true)
        assertFailure(.unavailable) { _ = try scene.prepare(.discord) }
        browser.complete(true)
        XCTAssertEqual(scene.handoff, .browserAccepted)
        XCTAssertEqual(scene.handoffDestination, .issues)
        XCTAssertEqual(browser.urls.count, 1)
        XCTAssertNil(scene.failure)
        XCTAssertNil(otherScene.handoff)
    }

    func testClaimedMailPreservesItsExactCallbackAcrossNavigation() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.email)
        try model.answer(review.answer(.approve), canComposeMail: { true }, open: browser.open)
        _ = try model.claimMail(review.id, available: true, version: "1.2")
        model.leave()
        XCTAssertEqual(model.handoff, .mailOpened)
        model.finishMail(DecisionID(UUID()), cancelled: true)
        XCTAssertEqual(model.mail?.id, review.id)
        model.finishMail(review.id, cancelled: true)
        XCTAssertNil(model.mail)
        XCTAssertEqual(model.handoff, .cancelled)
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testMissingBrowserAcknowledgmentIsUnknownAndNeverRedispatches() async throws {
        let (ticks, expiry) = AsyncStream<Void>.makeStream()
        let model = makeModel(wait: { _ in
            var iterator = ticks.makeAsyncIterator()
            _ = await iterator.next()
        })
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.patreon)
        try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
        let observed = expectation(description: "Expiry produces a typed unknown handoff")
        let observation = model.$failure.sink { failure in
            if failure?.code == .deadlineExceeded { observed.fulfill() }
        }
        defer {
            observation.cancel()
            expiry.finish()
        }
        expiry.yield()
        await fulfillment(of: [observed], timeout: 2)
        XCTAssertEqual(model.failure?.effectCertainty, .unknown)
        XCTAssertEqual(model.failure?.operationID, review.request.operationID)
        browser.complete(true)
        XCTAssertEqual(model.failure?.recoveryAction, .reconcileEffect)
        XCTAssertEqual(browser.urls.count, 1)
    }

    func testUnavailableMailDoesNotOpenAnyURLOrCreateADraft() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.email)
        assertFailure(.unavailable) {
            try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
        }
        XCTAssertNil(model.mail)
        XCTAssertNil(model.review)
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testNativeMailAdmissionIsExactSingleUseAndSanitized() throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let first = try model.prepare(.email)
        try model.answer(first.answer(.approve), canComposeMail: { true }, open: browser.open)
        assertFailure(.unavailable) { _ = try model.claimMail(first.id, available: false, version: "1.2.3") }
        let draft = try model.claimMail(first.id, available: true, version: "1.2.3")
        XCTAssertEqual(draft.subject, "byStore 1.2.3 Feedback")
        XCTAssertEqual(SupportMailDraft.recipient, "support@sidestore.io")
        assertFailure(.staleGeneration) { _ = try model.claimMail(first.id, available: true, version: "1") }
        model.finishMail(first.id)

        let second = try model.prepare(.email)
        try model.answer(second.answer(.approve), canComposeMail: { true }, open: browser.open)
        model.finishMail(first.id)
        XCTAssertEqual(model.mail?.id, second.id)
        model.setForeground(false)
        model.setForeground(true)
        assertFailure(.staleGeneration) { _ = try model.claimMail(second.id, available: true, version: "1") }
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testVersionAndTypedDiagnosticsNeverIncludePrivateValues() throws {
        let sentinel = "PRIVATE-ACCOUNT-1ddc"
        let inputs = [nil, "", sentinel, "2.0\r\nBcc: \(sentinel)", "2..0", ".2", "٣.٢", String(repeating: "1", count: 33)]
        for input in inputs {
            XCTAssertEqual(SupportMailDraft(version: input).subject, "byStore Feedback")
            XCTAssertFalse(String(reflecting: SupportMailDraft(version: input)).contains(sentinel))
        }
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.email)
        do {
            try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
            XCTFail("Mail admission should fail")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            for diagnostic in [String(describing: failure), String(reflecting: failure), failure.localizedDescription] {
                XCTAssertFalse(diagnostic.contains(sentinel))
                XCTAssertFalse(diagnostic.contains(SupportMailDraft.recipient))
                XCTAssertFalse(diagnostic.contains(review.request.operationID.rawValue.uuidString))
            }
        }
    }

    func testMissingInvalidAndOversizedOfflineNoticesFailWithSafeClassification() throws {
        let missing = try NoticeBundleFixture()
        defer { missing.remove() }
        assertFailure(.unavailable) { _ = try SupportNoticeDocument.notices.read(from: missing.bundle) }

        for bytes in [Data([0xff, 0xfe, 0x00]), Data(repeating: 0x41, count: 128 * 1_024 + 1)] {
            let fixture = try NoticeBundleFixture(files: ["LICENSE.txt": bytes])
            defer { fixture.remove() }
            assertFailure(.integrityFailure) { _ = try SupportNoticeDocument.openSSL.read(from: fixture.bundle) }
        }
    }

    func testOfflineNoticeReadPreservesExactUTF8() throws {
        let expected = ["License © 2026\n\nFull text.\n", "Local notices.\n", "OpenSSL text.\n", "SemanticVersion text.\n"]
        let files = Dictionary(uniqueKeysWithValues: zip(["LICENSE", "THIRD_PARTY_NOTICES.md", "LICENSE.txt", "SemanticVersion-LICENSE.txt"], expected)
            .map { ($0, Data($1.utf8)) })
        let fixture = try NoticeBundleFixture(files: files)
        defer { fixture.remove() }
        let actual = try SupportNoticeDocument.allCases.map { try $0.read(from: fixture.bundle) }
        XCTAssertEqual(actual, expected)
    }

    func testCancelledApprovalDoesNotDispatch() async throws {
        let model = makeModel()
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.issues)
        let task = Task { @MainActor in
            self.assertFailure(.cancelled) {
                try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
            }
        }
        task.cancel()
        await task.value
        XCTAssertTrue(browser.urls.isEmpty)
    }

    func testBrowserAcknowledgmentAtExpiredFenceDoesNotClaimSuccess() throws {
        let clock = SupportTestClock()
        let model = makeModel(clock: clock)
        let browser = SupportBrowserProbe()
        let review = try model.prepare(.issues)
        try model.answer(review.answer(.approve), canComposeMail: { false }, open: browser.open)
        clock.advance(to: review.request.deadline.instant)
        browser.complete(true)
        XCTAssertEqual(model.failure?.effectCertainty, .unknown)
        XCTAssertEqual(model.failure?.code, .deadlineExceeded)
        XCTAssertEqual(browser.urls.count, 1)
    }

#if os(iOS)
    func testAppHostedBundleContainsTheThreeOfflineNotices() throws {
        let documents = try SupportNoticeDocument.allCases.map { try $0.read(from: .main) }
        XCTAssertTrue(documents[0].contains("GNU AFFERO GENERAL PUBLIC LICENSE"))
        XCTAssertTrue(documents[1].contains("byStore licensing and third-party notices"))
        XCTAssertTrue(documents[1].contains("OpenSSL 3.5.10"))
        XCTAssertTrue(documents[2].contains("Apache License"))
    }
#endif

    private func makeModel(clock: any MonotonicClock = DeterministicTestClock(instant: MonotonicInstant(uptimeNanoseconds: 1)),
                           wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) })
        -> SupportFeedbackModel {
        let model = SupportFeedbackModel(clock: clock, wait: wait)
        model.setForeground(true)
        return model
    }

    private func assertFailure(_ expected: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), file: file, line: line) {
            XCTAssertEqual(($0 as? Failure)?.code, expected, file: file, line: line)
        }
    }
}

@MainActor
private final class SupportBrowserProbe {
    private(set) var urls: [URL] = []
    private(set) var completion: (@MainActor @Sendable (Bool) -> Void)?

    func open(_ url: URL, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        urls.append(url)
        self.completion = completion
    }

    func complete(_ accepted: Bool) {
        let callback = completion
        completion = nil
        callback?(accepted)
    }
}

private final class SupportTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 1)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private struct NoticeBundleFixture {
    let directory: URL
    let bundle: Bundle

    init(files: [String: Data] = [:]) throws {
        let name = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("support-\(name).bundle")
#if os(macOS)
        let infoDirectory = directory.appendingPathComponent("Contents")
        let resources = infoDirectory.appendingPathComponent("Resources")
#else
        let infoDirectory = directory
        let resources = directory
#endif
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.support.\(name)",
             "CFBundlePackageType": "BNDL"], format: .xml, options: 0)
        try info.write(to: infoDirectory.appendingPathComponent("Info.plist"))
        self.directory = directory
        for (name, bytes) in files { try bytes.write(to: resources.appendingPathComponent(name)) }
        bundle = try XCTUnwrap(Bundle(url: directory))
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
