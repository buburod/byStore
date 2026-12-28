@_spi(PortalTransport) import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTACC0006Tests: XCTestCase {
    func testOneFreeTeamFromTheScopedPortalReadIsSelectedWithoutPrompting() async throws {
        let f = try SelectionFixture()
        let owner = SelectionWriter(f.initial)
        let wire = TeamListingWire()
        let adapter = SideSignPortalAdapter(transport: wire,
            readAuthority: { .init(lease: $0, configuration: .init(rawValue: 1), program: .unknown) },
            clock: f.clock, recordID: { _ in .init(UUID()) })
        let workflow = f.workflow(portal: adapter, writer: owner)
        let selected = try await f.select(workflow) { _, _, _ in
            XCTFail("One authenticated team needs no picker")
            return nil
        }
        XCTAssertEqual(selected.account.memberships.map(\.program), [.free])
        XCTAssertEqual(selected.scope.teamID, AppleTeamID(rawValue: "PRIVATE-FREE"))
        XCTAssertEqual(selected.account.reference.accountID, f.initial.account.reference.accountID)
        XCTAssertEqual(selected.selectionRevision, 2)
        let requests = await wire.paths
        let sent = await owner.writes
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(try XCTUnwrap(requests.first).hasSuffix("/listTeams.action"))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.previous, f.initial)
        XCTAssertEqual(sent.first?.session, f.session)
    }

    func testMultipleTeamsPromptForExactChoiceAndPreserveProgram() async throws {
        let f = try SelectionFixture()
        let free = try f.team("PRIVATE-FREE", program: .free)
        let paid = try f.team("PRIVATE-PAID", program: .paid)
        let portal = SelectionPortal([free, paid])
        let owner = SelectionWriter(f.initial)
        let workflow = f.workflow(portal: portal, writer: owner)
        let chosen = try await f.select(workflow) { teams, operation, deadline in
            XCTAssertEqual(teams, [free, paid])
            XCTAssertEqual(operation, f.operation)
            XCTAssertEqual(deadline, f.deadline)
            return paid.accountTeam
        }
        XCTAssertEqual(chosen.account.selectedMembership?.accountTeam, paid.accountTeam)
        XCTAssertEqual(chosen.account.memberships.map(\.program), [.paid])
        let writes = await owner.writes
        let otherCalls = await portal.otherCalls
        XCTAssertEqual(writes.map(\.selected), [paid])
        XCTAssertEqual(otherCalls, 0)
    }

    func testNoTeamsAndCancelledChoicePreserveTheSelection() async throws {
        let f = try SelectionFixture()
        let owner = SelectionWriter(f.initial)
        let empty = f.workflow(portal: SelectionPortal([]), writer: owner)
        await expect(.unavailable, f) {
            _ = try await f.select(empty) { _, _, _ in
                XCTFail("An empty listing cannot display actionable choices")
                return nil
            }
        }
        let two = SelectionPortal([try f.team("PRIVATE-FREE", program: .free), try f.team("PRIVATE-PAID", program: .paid)])
        await expect(.cancelled, f) { _ = try await f.select(f.workflow(portal: two, writer: owner)) { _, _, _ in nil } }
        let writes = await owner.writes
        let current = await owner.state
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(current, f.initial)
    }

    func testDuplicateForeignInactiveAndForgedChoicesNeverCommit() async throws {
        let f = try SelectionFixture()
        let owner = SelectionWriter(f.initial)
        let team = try f.team("PRIVATE-ONE", program: .free)
        let foreign = try f.team("PRIVATE-ONE", program: .free, account: .init(UUID()))
        let inactive = try f.team("PRIVATE-SUSPENDED", program: .paid, status: .suspended)
        for (code, choices) in [(FailureCode.integrityFailure, [team, team]), (.staleGeneration, [foreign]), (.unavailable, [inactive])] {
            await expect(code, f) {
                _ = try await f.select(f.workflow(portal: SelectionPortal(choices), writer: owner)) { _, _, _ in
                    XCTFail("Invalid selection should fail before prompting")
                    return nil
                }
            }
        }
        let valid = SelectionPortal([team, try f.team("PRIVATE-TWO", program: .paid)])
        await expect(.staleGeneration, f) {
            _ = try await f.select(f.workflow(portal: valid, writer: owner)) { _, _, _ in foreign.accountTeam }
        }
        let writes = await owner.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testAChangedSelectionWhileChoosingAndBackgroundAttemptsCannotWrite() async throws {
        let f = try SelectionFixture()
        let owner = SelectionWriter(f.initial)
        let one = try f.team("PRIVATE-ONE", program: .free)
        let two = try f.team("PRIVATE-TWO", program: .paid)
        let portal = SelectionPortal([one, two])
        let workflow = f.workflow(portal: portal, writer: owner)
        await expect(.userRejected, f) {
            _ = try await f.select(workflow, interaction: .backgroundReadOnly) { _, _, _ in
                XCTFail("Headless team selection cannot prompt")
                return nil
            }
        }
        let initialReads = await portal.reads
        XCTAssertEqual(initialReads, 0)
        await expect(.staleGeneration, f) {
            _ = try await f.select(workflow) { _, _, _ in
                await owner.advance()
                return one.accountTeam
            }
        }
        let writes = await owner.writes
        let state = await owner.state
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(state.selectionRevision, 2)
    }

    func testLostOrMismatchedCommitReceiptRequiresReconciliationWithoutRetry() async throws {
        let f = try SelectionFixture()
        let one = try f.team("PRIVATE-ONE", program: .free)
        for behavior in [SelectionWriter.Result.lostReceipt, .wrongReceipt] {
            let owner = SelectionWriter(f.initial, result: behavior)
            let workflow = f.workflow(portal: SelectionPortal([one]), writer: owner)
            await expect(.unknownOutcome, f) { _ = try await f.select(workflow) { _, _, _ in nil } }
            let writes = await owner.writes
            let current = await owner.state
            XCTAssertEqual(writes.count, 1)
            XCTAssertEqual(current.account.selectedMembership?.accountTeam, one.accountTeam)
        }
    }

    func testExpiredOrCancelledRequestsNeverReachThePortal() async throws {
        let f = try SelectionFixture()
        let portal = SelectionPortal([])
        let workflow = f.workflow(portal: portal, writer: SelectionWriter(f.initial))
        await expect(.deadlineExceeded, f) {
            _ = try await f.select(workflow, deadline: .init(instant: f.clock.now())) { _, _, _ in nil }
        }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await f.select(workflow) { _, _, _ in nil }
                return nil as Failure?
            } catch { return error as? Failure }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
        let reads = await portal.reads
        XCTAssertEqual(reads, 0)
    }

    private func expect(_ code: FailureCode, _ fixture: SelectionFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed selection failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.scope, fixture.initial.scope.scope, file: file, line: line)
            XCTAssertEqual(failure?.attemptID, fixture.operation.attemptID, file: file, line: line)
            if code == .unknownOutcome {
                XCTAssertEqual(failure?.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains("private-sentinel"), file: file, line: line)
                XCTAssertFalse(output.contains("PRIVATE-"), file: file, line: line)
                XCTAssertFalse(output.contains(fixture.initial.scope.accountID.rawValue.uuidString), file: file, line: line)
            }
        }
    }
}

private struct SelectionFixture: Sendable {
    let clock = SelectionClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    let initial: TeamSelection.State
    let session: SessionLease

    init() throws {
        let scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1))
        let account = try AccountSnapshot(reference: .init(accountID: scope.accountID, revision: .init(rawValue: 1),
            generation: .init(rawValue: 1)), emailLocator: .init(rawValue: "private-sentinel@example.test"), displayName: nil,
            verifiedIdentity: .init(claim: .init(realmID: .init(rawValue: "fixture"), dsid: .init(rawValue: "private-sentinel"))),
            status: .verified, selectedMembership: nil, memberships: [])
        initial = .init(account: account, scope: scope, selectionRevision: 1)
        let reference = SessionReference(sessionID: .init(UUID()), accountID: scope.accountID,
            accountGeneration: account.reference.generation, sessionGeneration: .init(rawValue: 1),
            providerPolicy: try .init(providerID: .init("fixture"), revision: .init(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: scope.scope, generations: scope.generations, protectionClass: .accountCredential)
        session = try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: .portalRead,
            credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
    }

    func team(_ id: String, program: AppleDeveloperProgram, account: AccountID? = nil, status: PortalTeamStatus = .active) throws
        -> TeamDescriptor {
        try .init(accountTeam: .init(accountID: account ?? initial.scope.accountID, appleTeamID: .init(rawValue: id)),
                  displayName: .init(rawValue: "private-sentinel"), kind: .individual, program: program, status: status)
    }

    func workflow(portal: any PortalPort, writer: SelectionWriter) -> TeamSelection {
        .init(portal: portal, clock: clock, readState: { _, _, _ in await writer.state }, commit: { try await writer.apply($0) })
    }

    func select(_ workflow: TeamSelection, interaction: InteractionPolicy = .foreground, deadline: MonotonicDeadline? = nil,
                choose: TeamSelection.ChooseTeam) async throws -> TeamSelection.State {
        try await workflow.select(operation: operation, expected: initial, session: session, interaction: interaction,
                                  deadline: deadline ?? self.deadline, choose: choose)
    }
}

private struct SelectionClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor SelectionWriter {
    enum Result: Sendable { case confirmed, lostReceipt, wrongReceipt }
    private(set) var state: TeamSelection.State
    private(set) var writes: [TeamSelection.Change] = []
    private let result: Result

    init(_ state: TeamSelection.State, result: Result = .confirmed) {
        self.state = state
        self.result = result
    }

    func advance() {
        state = .init(account: state.account, scope: state.scope, selectionRevision: state.selectionRevision + 1)
    }

    func apply(_ change: TeamSelection.Change) throws -> TeamSelection.State {
        guard state == change.previous else { throw CocoaError(.validationMissingMandatoryProperty) }
        writes.append(change)
        let account = state.account
        let old = state.scope
        let chosen = change.selected
        let member = TeamMembershipReference(membershipID: .init(UUID()), accountTeam: chosen.accountTeam, revision: .init(rawValue: 1))
        let metadata = try TeamMembershipSnapshot(reference: member, displayName: chosen.displayName.rawValue,
            kind: chosen.kind, program: chosen.program, fetchedAt: Date(timeIntervalSince1970: 1))
        let next = try AccountSnapshot(reference: .init(accountID: account.reference.accountID, revision: .init(rawValue: 2),
            generation: account.reference.generation), emailLocator: account.emailLocator, displayName: nil,
            verifiedIdentity: account.verifiedIdentity, status: .verified, selectedMembership: member, memberships: [metadata])
        let scope = try AccountTeamScope(installationID: old.installationID, accountID: old.accountID,
            accountGeneration: account.reference.generation, sessionGeneration: old.generations.session,
            teamID: chosen.accountTeam.appleTeamID, teamGeneration: .init(rawValue: 1))
        let previous = state
        state = .init(account: next, scope: scope, selectionRevision: state.selectionRevision + 1)
        switch result {
        case .confirmed: return state
        case .wrongReceipt: return previous
        case .lostReceipt: throw CocoaError(.fileWriteUnknown)
        }
    }
}

private actor SelectionPortal: PortalPort {
    let listing: [TeamDescriptor]
    private(set) var reads = 0
    private(set) var otherCalls = 0

    init(_ listing: [TeamDescriptor]) { self.listing = listing }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        reads += 1
        return listing
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        otherCalls += 1
        throw CocoaError(.featureUnsupported)
    }
    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        otherCalls += 1
        throw CocoaError(.featureUnsupported)
    }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        otherCalls += 1
        throw CocoaError(.featureUnsupported)
    }
}

private actor TeamListingWire: PortalScopedTransport {
    private(set) var paths: [String] = []

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        paths.append(request.url.path)
        let reply = #"{"resultCode":0,"teams":[{"teamId":"PRIVATE-FREE","name":"Fixture","teamType":3}]}"#
        return .init(requestID: request.id, url: request.url, status: 200, body: Data(reply.utf8), complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw CocoaError(.featureUnsupported)
    }
}
