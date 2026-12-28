import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTJIT0007Tests: XCTestCase {
    func testExactThreePathsAndRedactedInspector() async throws {
        for action in Inspector.Action.allCases {
            let f = try Fixture(action)
            let captured = Requests()
            let inspector = f.make { url, deadline in
                await captured.record(url, deadline: deadline)
                return .init(url: url, statusCode: 200, body: Data(
                    #"{"version":"1.2.3","private-token":"fixture-secret-credential","device":"PRIVATE-SERIAL"}"#.utf8
                ))
            }
            let report = try await inspector.inspect(f.request)
            let requests = await captured.urls
            XCTAssertEqual(requests.map(\.path), [f.expectedPath])
            XCTAssertEqual(requests.map(\.scheme), ["https"])
            XCTAssertEqual(requests.map(\.host), [Fixture.hostname])
            XCTAssertEqual(report.action, action)
            XCTAssertTrue(report.isSuccessfulHTTP)
            XCTAssertEqual(report.evidence.level, .serviceAcknowledged)
            XCTAssertEqual(report.body, action == .version ? .version("1.2.3") : .textRedacted)
            for view in [report.copySummary, String(reflecting: report), String(describing: f.request)] {
                XCTAssertFalse(view.contains(Fixture.hostname))
                XCTAssertFalse(view.contains("fixture-secret-credential"))
                XCTAssertFalse(view.contains("PRIVATE-SERIAL"))
            }
        }
    }

    func testErrorResponseBinaryAndMisleadingSuccessAreOnlyDiagnosticEvidence() async throws {
        let f = try Fixture(.ping)
        let refused = try await f.make { url, _ in
            .init(url: url, statusCode: 403, body: Data("Enabled JIT for PrivateApp".utf8))
        }.inspect(f.request)
        XCTAssertFalse(refused.isSuccessfulHTTP)
        XCTAssertEqual(refused.statusCode, 403)
        XCTAssertEqual(refused.body, .textRedacted)
        let binary = try await f.make { url, _ in
            .init(url: url, statusCode: 200, body: Data([255, 254]))
        }.inspect(f.request)
        XCTAssertEqual(binary.body, .binary)
        XCTAssertEqual(binary.evidence.level, .serviceAcknowledged)
        let f2 = try Fixture(.version)
        let version = try await f2.make { url, _ in
            .init(url: url, statusCode: 200, body: Data("v2.1".utf8))
        }.inspect(f2.request)
        XCTAssertEqual(version.body, .version("2.1"))
        let privateAddress = try await f2.make { url, _ in
            .init(url: url, statusCode: 200, body: Data(#"{"version":"10.90.10.70"}"#.utf8))
        }.inspect(f2.request)
        XCTAssertEqual(privateAddress.body, .textRedacted)
    }

    func testInvalidCredentialsRedirectAndResponseBudget() async throws {
        XCTAssertThrowsError(try JITServerOrigin(URL(string: "https://fake:secret@fixture.example.test")!))
        let f = try Fixture(.version)
        let redirected = f.make { _, _ in
            .init(url: URL(string: "http://alternate.example.test/ver/")!, statusCode: 200, body: Data("1.0".utf8))
        }
        await assertFailure(.transportFailure) { _ = try await redirected.inspect(f.request) }
        let oversized = f.make { url, _ in
            .init(url: url, statusCode: 200, body: Data(repeating: 65, count: 4_097))
        }
        await assertFailure(.integrityFailure) { _ = try await oversized.inspect(f.request) }
    }

    func testPlaintextRequiresCurrentActionAndOriginDecision() async throws {
        let f = try Fixture(.refresh, plaintext: true)
        let capture = Requests()
        let optedIn = try XCTUnwrap(f.request.consent)
        let authority = ConsentOwner(action: .refresh, selection: f.request.selection, expected: optedIn)
        let transport: SideJITServerIntegration.Transport = { url, deadline in
            await capture.record(url, deadline: deadline)
            return .init(url: url, statusCode: 200, body: Data())
        }
        await assertFailure(.userRejected) { _ = try await f.make(transport: transport).inspect(f.request) }
        let admitted = f.make(consume: { try await authority.consume($0, $1) }, transport: transport)
        _ = try await admitted.inspect(f.request)
        await assertFailure(.userRejected) { _ = try await admitted.inspect(f.request) }
        let urls = await capture.urls
        XCTAssertEqual(urls.count, 1)
        XCTAssertEqual(urls.first?.scheme, "http")
    }

    func testChangedSelectionOrScopeCannotReturnAnOldObservation() async throws {
        let f = try Fixture(.refresh)
        let tracker = SelectionTracker(selection: f.request.selection)
        let inspector = f.make(current: { _ in await tracker.current }) { url, _ in
            await tracker.changeRevision()
            return .init(url: url, statusCode: 200, body: Data())
        }
        await assertFailure(.staleGeneration, certainty: .unknown) { _ = try await inspector.inspect(f.request) }
        let calls = await tracker.changes
        XCTAssertEqual(calls, 1)
        let other = try Fixture(.ping)
        let never = f.make(current: { _ in other.request.selection }) { _, _ in
            XCTFail("Wrong scope must fail before dispatch")
            throw URLError(.badURL)
        }
        await assertFailure(.staleGeneration) { _ = try await never.inspect(f.request) }
    }

    func testCancellationDeadlineAndNetworkBudget() async throws {
        let f = try Fixture(.ping)
        let capture = Requests()
        let inspector = f.make { url, deadline in
            await capture.record(url, deadline: deadline)
            return .init(url: url, statusCode: 200, body: Data())
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await inspector.inspect(f.request)
        }
        await assertFailure(.cancelled, certainty: .cancelled) { _ = try await cancelled.value }
        let expired = f.make(clock: Clock(time: f.request.context.deadline.instant.uptimeNanoseconds)) { _, _ in
            XCTFail("Expired request must not reach transport")
            throw URLError(.timedOut)
        }
        await assertFailure(.deadlineExceeded) { _ = try await expired.inspect(f.request) }
        _ = try await inspector.inspect(f.request)
        let deadline = await capture.deadlines.first
        XCTAssertEqual(deadline?.instant.uptimeNanoseconds, 2_000_000_010)
    }

    func testRefreshFailurePreservesUncertaintyAndPrimaryCodeWithoutRetry() async throws {
        let f = try Fixture(.refresh)
        let capture = Requests()
        let failure = Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .cleaning,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
        let inspector = f.make { url, deadline in
            await capture.record(url, deadline: deadline)
            throw failure
        }
        await assertFailure(.persistenceFailure, certainty: .unknown) { _ = try await inspector.inspect(f.request) }
        let calls = await capture.urls.count
        XCTAssertEqual(calls, 1)
    }

    private func assertFailure(_ expected: FailureCode, certainty: EffectCertainty = .unavailable,
                               _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected typed diagnostic failure") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, expected)
            XCTAssertEqual(failure.effectCertainty, certainty)
            XCTAssertFalse(String(describing: failure).contains(Fixture.hostname))
            XCTAssertFalse(String(reflecting: failure).contains("fixture-secret-credential"))
        } catch { XCTFail("Unexpected error type \(type(of: error))") }
    }
}

private typealias Inspector = SideJITDiagnosticsAndResponseInspector

private struct Fixture: Sendable {
    static let hostname = "private-sidejit.example.test"
    let request: Inspector.Request
    let expectedPath: String

    init(_ action: Inspector.Action, plaintext: Bool = false) throws {
        let scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()))
        let generations = ContextGenerations(account: .init(rawValue: 4))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations,
                                           deadline: .init(instant: .init(uptimeNanoseconds: 5_000_000_010)))
        let origin = try JITServerOrigin(XCTUnwrap(URL(string: "\(plaintext ? "http" : "https")://\(Self.hostname):8443")))
        let selection = Inspector.Selection(origin: origin, scope: scope, generations: generations,
                                            configurationRevision: .init(rawValue: 3))
        var consent: JITServerConsent?
        if plaintext {
            let offer = try DecisionRequest(id: .init(UUID()), operationID: operation.operationID,
                attemptID: operation.attemptID, generations: generations, deadline: context.deadline, choices: [.approve, .reject])
            let answer = DecisionAnswer(requestID: offer.id, operationID: operation.operationID,
                attemptID: operation.attemptID, generations: generations, choice: .approve)
            consent = try JITServerConsent(origin: origin, request: offer, answer: answer)
        }
        request = try Inspector.Request(action: action, selection: selection, context: context,
                                        interaction: .foreground, consent: consent)
        expectedPath = action.endpoint == "/" ? "/" : String(action.endpoint.dropLast())
    }

    func make(current: (@Sendable (Inspector.Request) async throws -> Inspector.Selection)? = nil,
              consume: (@Sendable (Inspector.Request, JITServerConsent) async throws -> Void)? = nil,
              clock: Clock = Clock(), transport: @escaping SideJITServerIntegration.Transport) -> Inspector {
        Inspector(currentSelection: current ?? { _ in self.request.selection }, consumeConsent: consume,
                  transport: transport, clock: clock)
    }
}

private struct Clock: MonotonicClock {
    var time: UInt64 = 10
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: time) }
}

private actor Requests {
    private(set) var urls: [URL] = []
    private(set) var deadlines: [MonotonicDeadline] = []
    func record(_ url: URL, deadline: MonotonicDeadline) {
        urls.append(url)
        deadlines.append(deadline)
    }
}

private actor SelectionTracker {
    private(set) var current: Inspector.Selection
    private(set) var changes = 0

    init(selection: Inspector.Selection) { current = selection }

    func changeRevision() {
        current = Inspector.Selection(origin: current.origin, scope: current.scope, generations: current.generations,
                                      configurationRevision: .init(rawValue: 5))
        changes += 1
    }
}

private actor ConsentOwner {
    let action: Inspector.Action
    let selection: Inspector.Selection
    let expected: JITServerConsent
    private var consumed = false

    init(action: Inspector.Action, selection: Inspector.Selection, expected: JITServerConsent) {
        self.action = action
        self.selection = selection
        self.expected = expected
    }

    func consume(_ request: Inspector.Request, _ consent: JITServerConsent) throws {
        guard !consumed, request.action == action, request.selection == selection, consent == expected else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .awaitingDecision,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none))
        }
        consumed = true
    }
}
