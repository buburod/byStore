import ByStoreDomain
import CryptoKit
import Foundation
import XCTest

/// The signed device runner checks independently collected M04 and operator observations.
/// The external QA procedure owns the actual service actions, their approval and the trace.
@MainActor
final class RemoteAnisetteAcceptanceTests: XCTestCase {
    func testLegacyReadback() throws { try verify(.legacy, function: #function) }
    func testFreshV3Readback() throws { try verify(.freshV3, function: #function) }
    func testReusedV3Readback() throws { try verify(.reusedV3, function: #function) }
    func testTransportDenialReadback() throws { try verify(.transportDenied, function: #function) }
    func testProvisioningDenialReadback() throws { try verify(.provisioningDenied, function: #function) }
    func testChangedOperatorReadback() throws { try verify(.operatorChanged, function: #function) }

    private typealias Harness = DeviceAcceptancePreflight

    private enum Scenario: String, Decodable {
        case legacy, freshV3, reusedV3, transportDenied, provisioningDenied, operatorChanged
    }

    private enum Outcome: String, Decodable {
        case acquired, transportDenied, provisioningDenied, staleOperator
    }

    /// The approved cell's exact bytes are bound by the runner's existing matrix revision.
    private struct Cell: Decodable {
        let version: Int
        let scenario: Scenario
        let endpoint: ByStoreDomain.SHA256Digest
        let operatorIdentity: ByStoreDomain.SHA256Digest
        let disclosure: ByStoreDomain.SHA256Digest
        let consent: ByStoreDomain.SHA256Digest
        let registryRevision: UInt64
        let configurationRevision: UInt64
        let providerGeneration: UInt64
    }

    /// Correlation is a digest of a non-secret observation identity. No credentials,
    /// headers, endpoint text, provisioning messages or reusable state enter the runner.
    private struct Readback: Decodable {
        let approvalID: UUID
        let product: ByStoreDomain.SHA256Digest
        let matrixRevision: ByStoreDomain.SHA256Digest
        let scope: Scope
        let generations: ContextGenerations
        let scenario: Scenario
        let endpoint: ByStoreDomain.SHA256Digest
        let operatorIdentity: ByStoreDomain.SHA256Digest
        let changedOperator: ByStoreDomain.SHA256Digest?
        let disclosure: ByStoreDomain.SHA256Digest
        let consent: ByStoreDomain.SHA256Digest
        let registryRevision: UInt64
        let configurationRevision: UInt64
        let providerGeneration: UInt64
        let correlation: ByStoreDomain.SHA256Digest
        let cleanupCorrelation: ByStoreDomain.SHA256Digest?
        let previousStateRevision: UInt64?
        let reusedProtectedState: Bool
        let resultingStateRevision: UInt64?
        let outcome: Outcome
        let dispatched: Bool
        let readbackAt: Date
    }

    private func verify(_ scenario: Scenario, function: String) throws {
        let inputs = ProcessInfo.processInfo.environment
        guard inputs[Harness.approvalVariable] != nil,
              let selected = inputs["BST_G03_SELECTED_RUN"],
              let signing = inputs["BST_G03_SIGNING_READBACK"],
              let matrix = inputs["BST_G03_APPROVED_CELL"],
              let owner = inputs["BST_G03_OWNER_READBACK"] else {
            throw XCTSkip("G03 requires the jointly approved signed cell and independent device and operator readback.")
        }

        let approval = try Harness.decodeApproval(inputs[Harness.approvalVariable])
        let selection = try decode(Harness.Selection.self, selected)
        let verifiedSigning = try decode(Harness.SigningEvidence.self, signing)
        let cell = try decode(Cell.self, matrix)
        let observed = try decode(Readback.self, owner)
        let revision = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(matrix.utf8))))
        let name = String(function.prefix(while: { $0 != "(" }))
        let testCase = "RemoteAnisetteAcceptanceTests/\(name)"
        guard selection.gate == .g03, selection.cases == [testCase], revision == selection.matrixRevision,
              cell.version == 1, cell.scenario == scenario else { throw Harness.Refusal.selectionMismatch }

        let admitted = try DeviceAcceptanceHarness.requireAdmission(selection: selection,
            currentScope: observed.scope, currentGenerations: observed.generations,
            verifiedSigning: verifiedSigning, testCase: testCase, action: .execute)
        guard observed.approvalID == admitted.approvalID, observed.product == verifiedSigning.product,
              observed.matrixRevision == revision, observed.scenario == scenario,
              observed.endpoint == cell.endpoint, observed.operatorIdentity == cell.operatorIdentity,
              observed.disclosure == cell.disclosure, observed.consent == cell.consent,
              observed.registryRevision == cell.registryRevision,
              observed.configurationRevision == cell.configurationRevision,
              observed.providerGeneration == cell.providerGeneration,
              observed.readbackAt <= Date(), observed.readbackAt < admitted.deadline else {
            throw Harness.Refusal.selectionMismatch
        }

        if let cleanup = observed.cleanupCorrelation {
            guard cleanup == observed.correlation else { throw Harness.Refusal.selectionMismatch }
            try Harness.checkSelection(selection, approval: approval, testCase: testCase, action: .cleanup, now: Date())
        }
        try verifyOutcome(observed)
    }

    private func verifyOutcome(_ result: Readback) throws {
        let preserved = result.previousStateRevision == result.resultingStateRevision
        let released = result.cleanupCorrelation != nil
        guard result.scenario == .operatorChanged || result.changedOperator == nil else {
            throw Harness.Refusal.selectionMismatch
        }
        let accepted: Bool
        switch result.scenario {
        case .legacy:
            accepted = result.outcome == .acquired && result.dispatched && !result.reusedProtectedState && preserved && released
        case .freshV3:
            accepted = result.outcome == .acquired && result.dispatched && !result.reusedProtectedState &&
                result.resultingStateRevision.map { previous in
                    result.previousStateRevision.map { previous > $0 } ?? true
                } == true && released
        case .reusedV3:
            accepted = result.outcome == .acquired && result.dispatched && result.reusedProtectedState
                && result.previousStateRevision != nil
                && preserved && released
        case .transportDenied:
            accepted = result.outcome == .transportDenied && preserved && (!result.dispatched || released)
        case .provisioningDenied:
            accepted = result.outcome == .provisioningDenied && result.dispatched && preserved && released
        case .operatorChanged:
            accepted = result.outcome == .staleOperator && !result.dispatched && preserved && !released
                && result.changedOperator.map { $0 != result.operatorIdentity } == true
        }
        guard accepted else { throw Harness.Refusal.selectionMismatch }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ contents: String) throws -> T {
        guard !contents.isEmpty, contents.utf8.count <= 64 * 1_024,
              let result = try? JSONDecoder().decode(type, from: Data(contents.utf8)) else {
            throw Harness.Refusal.invalidApproval
        }
        return result
    }
}
