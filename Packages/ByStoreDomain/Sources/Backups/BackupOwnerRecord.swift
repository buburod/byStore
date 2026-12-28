import Foundation

/// Natural keys for M12's durable material outside the existing BackupID manifest key.
@_spi(PrivateStore)
public enum BackupMaterialKey: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case staging(BackupID)
    case escrow(BackupID)
    case accountTransfer(AccountTransferCandidateID)

    public var description: String { "BackupMaterialKey(<redacted>)" }
    public var debugDescription: String { description }
}

/// Private owner metadata and exact M17 references. It carries no payload bytes, live
/// helper session, transferable secret, or authority to restore an account or app.
@_spi(PrivateStore)
public struct BackupOwnerRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Subject: Hashable, Sendable {
        case backup(BackupManifest)
        case material(BackupMaterialKey)
    }

    public enum State: String, Codable, Sendable {
        case staged
        case committed
        case tombstone
    }

    public let subject: Subject
    public let scope: Scope
    public let generations: ContextGenerations
    public let origin: OperationIdentity
    public let lastMutation: OperationIdentity
    public let revision: UInt64
    public let state: State
    public let resources: [RecoveryResource]

    public var key: StoreRecordKey {
        switch subject {
        case .backup(let manifest): .backup(manifest.id)
        case .material(let key): .backupMaterial(key)
        }
    }

    public var heldResources: [RecoveryResource] { state == .tombstone ? [] : resources }

    public init(subject: Subject, scope: Scope, generations: ContextGenerations, origin: OperationIdentity,
                lastMutation: OperationIdentity, revision: UInt64, state: State, resources: [RecoveryResource]) throws {
        func failure(_ code: FailureCode = .invalidInput) -> Failure {
            Failure(classification: .init(domain: .persistence, code: code, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: lastMutation.operationID, attemptID: lastMutation.attemptID, scope: scope)
        }
        guard revision > 0, !resources.isEmpty, resources.count <= Int(ArchivePolicy.maximumEntries) + 2,
              StoreRevision.generationsFit(generations, scope: scope),
              Set(resources.map(\.key.id)).count == resources.count else { throw failure() }
        switch subject {
        case .backup(let manifest):
            guard manifest.scope == scope, manifest.generations == generations, manifest.operation == origin,
                  scope.appID == .installed(manifest.installedKey),
                  (state == .tombstone || (state == .committed) == (manifest.completeness == .complete)) else {
                throw failure(.staleGeneration)
            }
            let originals = resources.filter { $0.key.partition.family == .artifactFiles }
            guard originals.count == 1, let original = originals.first, case .file(let originalFile) = original.reference,
                  originalFile.id == manifest.originalPayload.storageReferenceID,
                  originalFile.digest == manifest.originalPayload.id.digest.digest,
                  originalFile.byteCount == manifest.originalPayload.byteCount,
                  originalFile.revision == 2,
                  Self.matchesAncestor(scope, originalFile.scope) else { throw failure(.staleGeneration) }
            let content = manifest.entries.compactMap(\.content)
            var expected: [UUID: BackupContentReference] = [:]
            for entry in content {
                guard expected[entry.id].map({ $0 == entry }) ?? true else { throw failure(.conflictingIdentity) }
                expected[entry.id] = entry
            }
            guard expected[manifest.manifestReceipt.storageReferenceID] == nil else { throw failure(.conflictingIdentity) }
            let local = resources.filter { $0.key.partition.family == .backupState }
            guard local.count == expected.count + 1, original.key.id != manifest.manifestReceipt.storageReferenceID,
                  resources.count == local.count + 1 else { throw failure() }
            for resource in local {
                guard case .file(let file) = resource.reference,
                      file.scope == scope, file.generations == generations, file.operation == origin, file.revision == 2 else {
                    throw failure(.staleGeneration)
                }
                if file.id == manifest.manifestReceipt.storageReferenceID {
                    guard file.digest == manifest.id.manifestDigest.digest,
                          file.byteCount == manifest.manifestReceipt.byteCount else { throw failure(.integrityFailure) }
                } else {
                    guard let entry = expected[file.id], entry.digest == file.digest, entry.byteCount == file.byteCount else {
                        throw failure(.integrityFailure)
                    }
                }
            }
        case .material(let kind):
            guard state != .tombstone, resources.allSatisfy({
                $0.key.partition.scope == scope && $0.generations == generations
            }) else { throw failure(.staleGeneration) }
            for resource in resources {
                switch (kind, resource.reference, resource.key.partition.family) {
                case (.staging, .file(let file), .backupState):
                    guard scope.deviceID != nil, state == .staged, file.operation == origin else { throw failure() }
                case (.escrow, .vault, .backupState):
                    guard scope.accountID != nil else { throw failure() }
                case (.accountTransfer, .file(let file), .accountTransferState):
                    guard file.operation == origin, state == .staged || file.revision == 2 else { throw failure() }
                case (.accountTransfer, .vault, .accountTransferState):
                    guard scope.accountID != nil else { throw failure() }
                default:
                    throw failure()
                }
            }
        }
        self.subject = subject
        self.scope = scope
        self.generations = generations
        self.origin = origin
        self.lastMutation = lastMutation
        self.revision = revision
        self.state = state
        self.resources = resources.sorted { $0.key.id.uuidString < $1.key.id.uuidString }
    }

    private static func matchesAncestor(_ owner: Scope, _ resource: Scope) -> Bool {
        owner.installationID == resource.installationID
            && (resource.accountID == nil || owner.accountID == resource.accountID)
            && (resource.teamID == nil || owner.teamID == resource.teamID)
            && (resource.deviceID == nil || owner.deviceID == resource.deviceID)
            && (resource.appID == nil || owner.appID == resource.appID)
            && (resource.sourceID == nil || owner.sourceID == resource.sourceID)
    }

    public var description: String { "BackupOwnerRecord(state: \(state.rawValue), <redacted>)" }
    public var debugDescription: String { description }
}
