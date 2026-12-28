import ByStoreDomain
import Foundation

/// M12 selects the transfer format and checks the owner readback. The app supplies
/// M08 confined import and M17 staging adapters. No transfer commits or restores a backup.
@_spi(PrivateStore)
public struct BackupImportExport: Sendable {
    public enum ImportFormat: Sendable {
        case bstbV1(passphrase: SecretInput)
        case legacyZIP
        case legacyDirectory(authorization: FileScope, root: BackupRelativePath, selected: BackupRelativePath)
    }

    public struct Readback: Sendable {
        public let input: ArtifactLease
        public let manifest: BackupManifest
        public let authenticatedBackupID: BackupID?

        public init(input: ArtifactLease, manifest: BackupManifest, authenticatedBackupID: BackupID?) {
            self.input = input
            self.manifest = manifest
            self.authenticatedBackupID = authenticatedBackupID
        }
    }

    public struct Candidate: Sendable {
        public enum Provenance: Equatable, Sendable {
            case authenticatedBSTB
            case legacyZIP
            case legacyDirectory
        }

        public let manifest: BackupManifest
        public let input: ArtifactLease
        public let selection: SelectionContext
        public let provenance: Provenance
    }

    private let clock: any MonotonicClock
    private let revalidateImport: @Sendable (OperationIdentity, SelectionContext, InstalledApplicationExpectation) async throws -> Void
    private let read: @Sendable (ArtifactLease, ImportFormat) async throws -> Readback
    private let revalidateExport: @Sendable (BackupManifest, VaultScope) async throws -> Void
    private let stageBSTB: @Sendable (BackupManifest, VaultScope, ExportProtection, UUID) async throws -> ExportLease

    public init(
        clock: any MonotonicClock,
        revalidateImport: @escaping @Sendable (OperationIdentity, SelectionContext, InstalledApplicationExpectation) async throws -> Void,
        read: @escaping @Sendable (ArtifactLease, ImportFormat) async throws -> Readback,
        revalidateExport: @escaping @Sendable (BackupManifest, VaultScope) async throws -> Void,
        stageBSTB: @escaping @Sendable (BackupManifest, VaultScope, ExportProtection, UUID) async throws -> ExportLease
    ) {
        self.clock = clock
        self.revalidateImport = revalidateImport
        self.read = read
        self.revalidateExport = revalidateExport
        self.stageBSTB = stageBSTB
    }

    /// The reader returns only after confined staging and verified manifest readback.
    /// The owner may subsequently review the candidate and explicitly authorize promotion.
    public func inspect(
        _ input: ArtifactLease, operation: OperationIdentity, format: ImportFormat,
        selection: SelectionContext, target: InstalledApplicationExpectation,
        expectedRetainedBackup: BackupID? = nil
    ) async throws -> Candidate {
        let scope = selection.scope
        do {
            try checkpoint(operation, scope, selection.deadline)
            guard selection.selectedApplications == [.installed(id: target.installedApplicationID, key: target.key,
                                                                   revision: target.revision)] else {
                throw failure(.staleGeneration, operation, scope)
            }
            let provenance = try validateInput(input, operation: operation, format: format, selection: selection)
            try await revalidateImport(operation, selection, target)
            _ = try validateInput(input, operation: operation, format: format, selection: selection)

            let readback = try await read(input, format)
            _ = try validateInput(input, operation: operation, format: format, selection: selection)
            try await revalidateImport(operation, selection, target)
            _ = try validateInput(input, operation: operation, format: format, selection: selection)

            let manifest = readback.manifest
            guard readback.input == input, manifest.scope == scope,
                  manifest.installedApplicationID == target.installedApplicationID,
                  manifest.installedKey == target.key, manifest.originalBundleID == target.originalMainBundleID,
                  expectedRetainedBackup.map({ $0 == manifest.id }) ?? true else {
                throw failure(.staleGeneration, operation, scope)
            }
            let expectedAuthentication = provenance == .authenticatedBSTB ? manifest.id : nil
            guard readback.authenticatedBackupID == expectedAuthentication else {
                throw failure(.integrityFailure, operation, scope)
            }
            return Candidate(manifest: manifest, input: input, selection: selection, provenance: provenance)
        } catch {
            if error is CancellationError { throw failure(.cancelled, operation, scope) }
            throw correlated(error, operation, scope, otherwise: .unavailable)
        }
    }

    /// M17 alone may claim or retire the resulting lease. The binding is checked
    /// again after staging, whose result may already exist if authority was lost.
    public func prepareExport(
        _ backup: BackupManifest, authorization: VaultScope, protection: ExportProtection, handoffID: UUID
    ) async throws -> ExportLease {
        let operation = authorization.operation
        let scope = authorization.scope
        let generations = authorization.generations
        do {
            try checkpoint(operation, scope, authorization.deadline)
            guard scope == backup.scope else { throw failure(.staleGeneration, operation, scope) }
            guard authorization.owner == .backup, authorization.allowedActions.contains(.export),
                  authorization.allowedPurposes.contains(.backup),
                  protection.owner == .backup, protection.purpose == .backup,
                  protection.format == .backupArchive, protection.mode == .encrypted, protection.requiresPassphrase else {
                throw failure(.userRejected, operation, scope)
            }
            try protection.validate(operation: operation, scope: scope, generations: generations, at: clock.now())
            try await revalidateExport(backup, authorization)
            try checkpoint(operation, scope, authorization.deadline)
            try protection.validate(operation: operation, scope: scope, generations: generations, at: clock.now())
        } catch {
            if error is CancellationError { throw failure(.cancelled, operation, scope) }
            throw correlated(error, operation, scope, otherwise: .unavailable)
        }

        let lease: ExportLease
        do {
            lease = try await stageBSTB(backup, authorization, protection, handoffID)
        } catch {
            throw correlated(error, operation, scope, otherwise: .unknownOutcome)
        }
        do {
            try checkpoint(operation, scope, authorization.deadline)
            try await revalidateExport(backup, authorization)
            try checkpoint(operation, scope, authorization.deadline)
            try lease.validate(owner: .backup, protection: protection, handoffID: handoffID, operation: operation,
                               scope: scope, generations: generations, at: clock.now())
            guard lease.deadline.instant <= authorization.deadline.instant else {
                throw failure(.unknownOutcome, operation, scope)
            }
            return lease
        } catch {
            throw failure(.unknownOutcome, operation, scope)
        }
    }

    private func validateInput(
        _ input: ArtifactLease, operation: OperationIdentity, format: ImportFormat, selection: SelectionContext
    ) throws -> Candidate.Provenance {
        let scope = selection.scope
        let generations = selection.generations
        try checkpoint(operation, scope, selection.deadline)
        let now = clock.now()
        try input.validate(operation: operation, scope: scope, generations: generations, at: now)
        switch format {
        case .bstbV1(let passphrase):
            // The import secret may be consumed during read. This checks only
            // the immutable binding and lifetime, without a second claim.
            try passphrase.validate(issuer: .appPresentation, consumer: .backup, purpose: .backup,
                                    operation: operation, scope: scope, generations: generations, at: now)
            return .authenticatedBSTB
        case .legacyZIP:
            return .legacyZIP
        case .legacyDirectory(let authorization, let root, let selected):
            try authorization.validate(action: .enumerate, owner: .backup, operation: operation,
                                       scope: scope, generations: generations, at: now)
            try authorization.validate(action: .read, owner: .backup, operation: operation,
                                       scope: scope, generations: generations, at: now)
            let rootComponents = root.rawValue.split(separator: "/")
            let selectedComponents = selected.rawValue.split(separator: "/")
            guard selectedComponents.count >= rootComponents.count,
                  zip(rootComponents, selectedComponents).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else {
                throw failure(.userRejected, operation, scope)
            }
            return .legacyDirectory
        }
    }

    private func checkpoint(_ operation: OperationIdentity, _ scope: Scope, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, operation, scope) }
    }

    private func correlated(
        _ error: Error, _ operation: OperationIdentity, _ scope: Scope, otherwise code: FailureCode
    ) -> Failure {
        guard let typed = error as? Failure,
              typed.operationID.map({ $0 == operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == operation.attemptID }) ?? true,
              typed.scope.map({ $0 == scope }) ?? true else { return failure(code, operation, scope) }
        return Failure(classification: typed.classification, operationID: operation.operationID,
                       attemptID: operation.attemptID, scope: scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .security
        return Failure(classification: .init(domain: domain, code: code, phase: unknown ? .packaged : .validating,
            retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
