import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor
final class T02ContractAcceptanceTests: XCTestCase {
    func testExceededKDFBoundDoesNotClaimTheProtectedPassword() async throws {
        let f = try GSAFixture()
        let excessive = ScopedGSAProofAdapter.ServerChallenge(profile: .s2kFO,
            salt: GSAFixture.challenge.salt, rounds: ScopedGSAProofAdapter.maximumRounds + 1,
            publicKey: GSAFixture.challenge.publicKey)
        await expect(.invalidInput, f) {
            try await f.adapter().verify(f.input, authorization: f.authorization, begin: { _, _ in excessive },
                complete: { _ in throw UnexpectedCompletion() })
        }
        XCTAssertEqual(f.vault.borrowed, 0)
        XCTAssertEqual(f.clients.proofs, 0)
        XCTAssertEqual(f.clients.keyReads, 0)
    }

    func testTeamChangeDuringProofCompletionPreventsAnyKeyRelease() async throws {
        let f = try GSAFixture()
        let authority = ProofScopeWitness(scope: f.input.scope)
        let otherTeam = try AccountTeamScope(installationID: f.input.scope.installationID,
            accountID: f.input.scope.accountID, accountGeneration: XCTUnwrap(f.input.scope.generations.account),
            sessionGeneration: f.input.scope.generations.session, teamID: .init(rawValue: "TEAMTEST01"),
            teamGeneration: .init(rawValue: 1))
        let proof = f.adapter(current: { _ in (await authority.scope, f.input.providerPolicy) })
        await expect(.staleGeneration, f) {
            try await proof.verify(f.input, authorization: f.authorization,
                begin: { _, _ in GSAFixture.challenge }, complete: { _ in
                    await authority.select(otherTeam)
                    return GSAFixture.validServerProof
                })
        }
        XCTAssertEqual(f.vault.borrowed, 1)
        XCTAssertEqual(f.clients.proofs, 1)
        XCTAssertEqual(f.clients.keyReads, 0)
    }

    func testCancelledCompletedExchangeCannotReleaseOrReplayAKey() async throws {
        let f = try GSAFixture()
        let proof = f.adapter()
        let task = Task {
            await self.expect(.cancelled, f) {
                try await proof.verify(f.input, authorization: f.authorization,
                    begin: { _, _ in GSAFixture.challenge }, complete: { _ in
                        withUnsafeCurrentTask { $0?.cancel() }
                        return GSAFixture.validServerProof
                    })
            }
        }
        await task.value
        await expect(.userRejected, f) { try await f.verify(proof) }
        XCTAssertEqual(f.clients.keyReads, 0)
        XCTAssertEqual(f.vault.borrowed, 1)
    }

    private func expect(_ code: FailureCode, _ fixture: GSAFixture,
                        _ body: () async throws -> ScopedGSAProofAdapter.VerifiedSession,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("Unverified proof must not escape the owner.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let attempt = problem.attemptID { XCTAssertEqual(attempt, fixture.input.operation.attemptID) }
            XCTAssertFalse(String(describing: problem).contains("private-fixture"), file: file, line: line)
            XCTAssertFalse(String(reflecting: problem).contains("private-fixture"), file: file, line: line)
        } catch {
            XCTFail("Unexpected proof error.", file: file, line: line)
        }
    }

    private struct UnexpectedCompletion: Error {}
}

private actor ProofScopeWitness {
    private(set) var scope: AccountTeamScope
    init(scope: AccountTeamScope) { self.scope = scope }
    func select(_ replacement: AccountTeamScope) { scope = replacement }
}
