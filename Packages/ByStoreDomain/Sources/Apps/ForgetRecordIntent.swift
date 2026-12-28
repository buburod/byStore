import CryptoKit
import Foundation

/// A foreground request to stop tracking one exact installed slot.
/// The request does not confer authority to change the device or any retained resource.
public struct ForgetRecordIntent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let selection: SelectionContext
    public let operation: OperationIdentity
    public let expectedRecord: InstalledApplicationRevisionBinding
    public let plan: OperationPlan
    public let decision: DecisionRequest

    public init(selection: SelectionContext, operation: OperationIdentity, wallDeadline: OperationDeadline) throws {
        guard selection.selectedApplications.count == 1,
              let installed = selection.selectedApplications.first?.installedIdentity,
              selection.scope.appID == .installed(installed.key),
              selection.expectedInstalledRevisions.count == 1,
              let expected = selection.expectedInstalledRevisions.first,
              expected.installedApplicationID == installed.id, expected.key == installed.key,
              expected.revision == installed.revision, let requestID = operation.requestID,
              operation.parentOperationID == nil else {
            throw Self.failure(.invalidInput, operation: operation, scope: selection.scope)
        }
        guard selection.interactionPolicy == .foreground else {
            throw Self.failure(.userRejected, operation: operation, scope: selection.scope)
        }
        // The frozen context binds the natural slot and generations. Bind the exact record
        // incarnation and attempt as well, so the journal cannot deduplicate a different selection.
        let binding = [installed.id.rawValue.uuidString, String(installed.revision.rawValue), operation.attemptID.rawValue.uuidString]
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: JSONEncoder().encode(binding))))
        let context = try FrozenContext(operationID: operation.operationID, scope: selection.scope,
            configurationRevision: selection.configurationRevision, generations: selection.generations,
            deadline: wallDeadline, interactionPolicy: selection.interactionPolicy)
        self.selection = selection
        self.operation = operation
        expectedRecord = expected
        plan = try OperationPlan(kind: .forgetRecord, context: context, requestID: requestID,
                                 version: .init(revision: 1, digest: digest), deadline: selection.deadline)
        // A newly prepared selection always needs a new review, even when the caller
        // retained the operation IDs while editing the selected record.
        decision = try DecisionRequest(id: .init(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: selection.generations, deadline: selection.deadline,
            choices: [.approve, .reject])
    }

    public func validate(_ record: InstalledApplicationRecord) throws {
        guard record.scope == selection.scope, record.key == expectedRecord.key,
              record.installedApplicationID == expectedRecord.installedApplicationID,
              record.revision == expectedRecord.revision, record.activity != .tombstone else {
            throw failure(.staleGeneration)
        }
    }

    public func validate(_ approval: AppDecisionApproval, at now: MonotonicInstant) throws {
        guard approval.request == decision else { throw failure(.userRejected) }
        guard try approval.validate(context: selection, operationID: operation.operationID, attemptID: operation.attemptID,
                                    consumedDecisionIDs: [], at: now) == .approve else {
            throw failure(.userRejected)
        }
    }

    public func failure(_ code: FailureCode) -> Failure {
        Self.failure(code, operation: operation, scope: selection.scope)
    }

    private static func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .committing,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }

    public var description: String { "ForgetRecordIntent(<redacted>)" }
    public var debugDescription: String { description }
}

/// Carries the exact local-removal disclosure through M01's foreground decision boundary.
public struct ForgetRecordPrompt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let intent: ForgetRecordIntent
    public var request: DecisionRequest { intent.decision }

    public init(intent: ForgetRecordIntent) { self.intent = intent }

    public var description: String { "ForgetRecordPrompt(<redacted>)" }
    public var debugDescription: String { description }
}
