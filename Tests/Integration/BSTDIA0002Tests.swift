#if DEBUG
import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0002Tests: XCTestCase {
    func testFixtureRoundTripKeepsOnlyClosedSyntheticFields() async throws {
        let env = try TransferFixture()
        let cases: [DebugAccountJSONTransfer.Fixture] = [
            .init(lifecycle: .signedOut, teamAccess: .none, signingIdentityPresent: false, providerStatePresent: false),
            env.account,
            .init(lifecycle: .signedIn, teamAccess: .paid, signingIdentityPresent: false, providerStatePresent: true),
        ]
        for fixture in cases {
            let data = try await env.transfer.exportFixture(fixture, context: env.context, deadline: env.deadline)
            let repeated = try await env.transfer.exportFixture(fixture, context: env.context, deadline: env.deadline)
            let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), ["format", "version", "lifecycle", "teamAccess",
                "signingIdentityPresent", "providerStatePresent"])
            XCTAssertEqual(fields["format"] as? String, "byStore.debug-account-fixture")
            XCTAssertEqual(fields["version"] as? Int, 1)
            XCTAssertEqual(data, repeated)
            let pretty = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted])
            let restored = try await env.transfer.importFixture(pretty, context: env.context, deadline: env.deadline)
            XCTAssertEqual(restored, fixture)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(env.accountIdentity))
        }
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.reads, Array(repeating: env.context.scope, count: cases.count * 3))
        XCTAssertEqual(calls.writes, 0)
    }

    func testRejectsLegacyAccountMaterialAndRedactsPrivateInput() async throws {
        let env = try TransferFixture()
        let valid = try await env.bytes()
        let privateInput = "SyntheticPrivateCredentialSentinel"
        let field = "SyntheticPrivateFieldSentinel"
        let legacy = Data(#"{"email":"FixtureOnly@example.invalid","password":"\#(privateInput)","\#(field)":true}"#.utf8)
        let unexpected = valid.dropLast() + Data(#","\#(field)":"\#(privateInput)"}"#.utf8)
        let sentinels = [privateInput, field, "FixtureOnly@example.invalid", env.accountIdentity]
        for input in [legacy, unexpected] {
            await expect(.invalidInput, secrets: sentinels) {
                _ = try await env.transfer.importFixture(input, context: env.context, deadline: env.deadline)
            }
        }
        let after = try await env.transfer.importFixture(valid, context: env.context, deadline: env.deadline)
        XCTAssertEqual(after, env.account)
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.writes, 0)
    }

    func testRejectsDuplicateMembersMalformedShapeAndWrongVersion() async throws {
        let env = try TransferFixture()
        let valid = String(decoding: try await env.bytes(), as: UTF8.self)
        let cases = [
            "",
            "[]",
            String(valid.dropLast()),
            String(valid.dropLast()) + #","version":1}"#,
            String(valid.dropLast()) + #","versi\u006fn":1}"#,
            valid.replacingOccurrences(of: #""version":1"#, with: #""version":2"#),
            valid.replacingOccurrences(of: #""version":1"#, with: #""version":true"#),
            valid.replacingOccurrences(of: #""teamAccess":"free""#, with: #""teamAccess":"other""#),
            valid.replacingOccurrences(of: #""providerStatePresent":false"#, with: #""providerStatePresent":"false""#),
            valid.replacingOccurrences(of: #""providerStatePresent":false,"#, with: ""),
        ]
        XCTAssertEqual(Set(cases).count, cases.count)
        XCTAssertFalse(cases.contains(valid))
        for input in cases {
            await expect(.invalidInput) {
                _ = try await env.transfer.importFixture(Data(input.utf8), context: env.context, deadline: env.deadline)
            }
        }
    }

    func testImportAcceptsTheExactByteBoundAndRejectsOneExtraByte() async throws {
        let env = try TransferFixture()
        var exact = try await env.bytes()
        exact.append(Data(repeating: 0x20, count: DebugAccountJSONTransfer.maximumByteCount - exact.count))
        let accepted = try await env.transfer.importFixture(exact, context: env.context, deadline: env.deadline)
        XCTAssertEqual(accepted, env.account)
        exact.append(0x20)
        await expect(.invalidInput) {
            _ = try await env.transfer.importFixture(exact, context: env.context, deadline: env.deadline)
        }
    }

    func testBothDirectionsRequireTheExactScopeAndCurrentGenerations() async throws {
        let env = try TransferFixture()
        let bytes = try await env.bytes()
        let differentScope = try Scope(installationID: env.context.scope.installationID, accountID: .init(UUID()))
        let foreign = try env.context(scope: differentScope, generations: env.context.generations)
        let stale = try env.context(generations: .init(account: .init(rawValue: 3)))
        for invalid in [foreign, stale] {
            await expect(.staleGeneration) {
                _ = try await env.transfer.exportFixture(env.account, context: invalid, deadline: env.deadline)
            }
            await expect(.staleGeneration) {
                _ = try await env.transfer.importFixture(bytes, context: invalid, deadline: env.deadline)
            }
        }
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.reads, Array(repeating: env.context.scope, count: 3))
        XCTAssertEqual(calls.writes, 0)
    }

    func testCancellationBeforeReadDoesNotAskForAdmission() async throws {
        let env = try TransferFixture()
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await env.transfer.exportFixture(env.account, context: env.context, deadline: env.deadline)
            }.value
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await env.transfer.importFixture(Data(), context: env.context, deadline: env.deadline)
            }.value
        }
        let calls = await env.fence.requests()
        XCTAssertTrue(calls.reads.isEmpty)
        XCTAssertEqual(calls.writes, 0)
    }

    func testEachPathChecksCancellationAfterAuthorityReturns() async throws {
        let bytes = try await TransferFixture().bytes()
        let env = try TransferFixture { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                try await env.transfer.exportFixture(env.account, context: env.context, deadline: env.deadline)
            }.value
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                try await env.transfer.importFixture(bytes, context: env.context, deadline: env.deadline)
            }.value
        }
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.reads, [env.context.scope, env.context.scope])
        XCTAssertEqual(calls.writes, 0)
    }

    func testWallDeadlineBeforeReadAndMonotonicDeadlineWhileAdmitting() async throws {
        let env = try TransferFixture()
        let bytes = try await env.bytes()
        let expired = try env.context(generations: env.context.generations, wallExpiry: env.wall)
        await expect(.deadlineExceeded) {
            _ = try await env.transfer.importFixture(bytes, context: expired, deadline: env.deadline)
        }
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.reads.count, 1)
        let expiresWhileReading = try TransferFixture { clock in clock.expire() }
        await expect(.deadlineExceeded) {
            _ = try await expiresWhileReading.transfer.exportFixture(expiresWhileReading.account,
                context: expiresWhileReading.context, deadline: expiresWhileReading.deadline)
        }
        let counts = await expiresWhileReading.fence.requests()
        XCTAssertEqual(counts.reads, [expiresWhileReading.context.scope])
        XCTAssertEqual(counts.writes, 0)
    }

    func testAuthorityReadFailureIsRedactedAndLeavesNoMutation() async throws {
        let sentinel = "FixtureOnlyAuthorityObservation"
        let env = try TransferFixture { _ in throw TransferFixtureError.privateFailure(sentinel) }
        await expect(.unavailable, secrets: [sentinel, env.accountIdentity]) {
            _ = try await env.bytes()
        }
        let calls = await env.fence.requests()
        XCTAssertEqual(calls.reads, [env.context.scope])
        XCTAssertEqual(calls.writes, 0)
    }

    private func expect(
        _ code: FailureCode, certainty: EffectCertainty = .unavailable, secrets: [String] = [],
        file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected typed fixture failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            XCTAssertNil(failure.backendCode, file: file, line: line)
            for text in [String(describing: failure), String(reflecting: failure), (failure as NSError).localizedDescription] {
                XCTAssertFalse(secrets.contains(where: { text.contains($0) }), file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected error type", file: file, line: line)
        }
    }
}

private struct TransferFixture: Sendable {
    let fence: TransferFixtureFence
    let transfer: DebugAccountJSONTransfer
    let context: FrozenContext
    let account = DebugAccountJSONTransfer.Fixture(
        lifecycle: .challengeRequired, teamAccess: .free, signingIdentityPresent: true, providerStatePresent: false)
    let wall: Date
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let accountIdentity: String

    init(onRead: @escaping @Sendable (TransferFixtureClock) throws -> Void = { _ in }) throws {
        let accountUUID = UUID()
        accountIdentity = accountUUID.uuidString
        let scope = try Scope(installationID: .init(UUID()), accountID: .init(accountUUID))
        let generations = ContextGenerations(account: .init(rawValue: 4))
        let clock = TransferFixtureClock()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        wall = now
        fence = TransferFixtureFence {
            try onRead(clock)
            return generations
        }
        context = try FrozenContext(operationID: .init(UUID()), scope: scope, configurationRevision: .init(rawValue: 7),
            generations: generations, deadline: .init(instant: now.addingTimeInterval(30)), interactionPolicy: .foreground)
        transfer = .init(scope: scope, generations: fence, clock: clock, wallClock: { now })
    }

    func context(scope: Scope? = nil, generations: ContextGenerations, wallExpiry: Date? = nil) throws -> FrozenContext {
        try FrozenContext(operationID: context.operationID, scope: scope ?? context.scope,
            configurationRevision: context.configurationRevision, generations: generations,
            deadline: .init(instant: wallExpiry ?? context.deadline.instant), interactionPolicy: context.interactionPolicy)
    }

    func bytes() async throws -> Data {
        try await transfer.exportFixture(account, context: context, deadline: deadline)
    }
}

private enum TransferFixtureError: Error { case privateFailure(String), unauthorizedMutation }

private actor TransferFixtureFence: ConfigurationGenerationFence {
    private let read: @Sendable () throws -> ContextGenerations
    private var scopes: [Scope] = []
    private var mutations = 0

    init(read: @escaping @Sendable () throws -> ContextGenerations) { self.read = read }

    func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        scopes.append(scope)
        return try read()
    }

    func withExclusiveMutation(scope: Scope, expected: ContextGenerations, operation: OperationIdentity,
        deadline: MonotonicDeadline, body: @escaping @Sendable () async throws -> CommitReceipt) async throws -> CommitReceipt {
        mutations += 1
        throw TransferFixtureError.unauthorizedMutation
    }

    func requests() -> (reads: [Scope], writes: Int) { (scopes, mutations) }
}

private final class TransferFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: nanoseconds) } }
    func expire() { lock.withLock { nanoseconds = 20 } }
}
#endif
