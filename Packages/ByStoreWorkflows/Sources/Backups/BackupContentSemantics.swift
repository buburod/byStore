import ByStoreDomain
import Foundation

/// M12 validates the content observed from the exact protected helper candidate.
/// Verification creates a candidate manifest. Promotion stays with the backup owner.
public struct BackupContentSemantics: Sendable {
    public struct Omission: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Reason: Equatable, Sendable {
            case hidden, inbox, locked, unreadable, unsafeLink, unsupportedType
        }

        public let root: BackupDataRoot
        public let path: BackupRelativePath
        public let reason: Reason
        /// Known size from the confined stat of a regular entry. An omitted directory
        /// or other unmeasured object has no byte count.
        public let byteCount: UInt64?

        public init(root: BackupDataRoot, path: BackupRelativePath, reason: Reason, byteCount: UInt64?) {
            self.root = root
            self.path = path
            self.reason = reason
            self.byteCount = byteCount
        }

        public var description: String { "BackupContentOmission(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The authorized reader independently verifies the protected manifest bytes and every
    /// included entry. This value contains neither a container path nor publishing authority.
    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let manifestArtifact: ArtifactRef
        public let capturedRoots: [BackupDataRoot]
        public let entries: [BackupManifestEntry]
        public let omissions: [Omission]
        public let capturedAt: Date
        public let operatingSystemVersion: String
        public let profileMappingRevision: UInt64
        public let groupMappingRevision: UInt64

        public init(
            manifestArtifact: ArtifactRef, capturedRoots: [BackupDataRoot], entries: [BackupManifestEntry],
            omissions: [Omission], capturedAt: Date, operatingSystemVersion: String,
            profileMappingRevision: UInt64, groupMappingRevision: UInt64
        ) {
            self.manifestArtifact = manifestArtifact
            self.capturedRoots = capturedRoots
            self.entries = entries
            self.omissions = omissions
            self.capturedAt = capturedAt
            self.operatingSystemVersion = operatingSystemVersion
            self.profileMappingRevision = profileMappingRevision
            self.groupMappingRevision = groupMappingRevision
        }

        public var debugDescription: String { "BackupContentReadback(<redacted>)" }
    }

    public struct VerifiedCandidate: Sendable, CustomDebugStringConvertible {
        public let manifest: BackupManifest
        public let omissions: [Omission]
        public let knownOmittedBytes: UInt64
        public let mayOfferIncompleteCandidate: Bool

        public var debugDescription: String { "VerifiedBackupCandidate(<redacted>)" }
    }

    private let clock: any MonotonicClock
    private let revalidate: @Sendable (BackupPlan) async throws -> Void
    private let read: @Sendable (BackupPlan, HelperReceipt) async throws -> Readback

    public init(
        clock: any MonotonicClock,
        revalidate: @escaping @Sendable (BackupPlan) async throws -> Void,
        readVerifiedCandidate: @escaping @Sendable (BackupPlan, HelperReceipt) async throws -> Readback
    ) {
        self.clock = clock
        self.revalidate = revalidate
        self.read = readVerifiedCandidate
    }

    public static func roots(for target: InstalledApplicationRecord, managerGroup: AccountTeamResourceID) -> [BackupDataRoot] {
        let manager = folded(managerGroup.rawValue)
        let groups = Set(target.appGroups + target.extensions.flatMap(\.appGroups)).filter {
            $0.kind == .appGroup && $0.accountTeam.accountID == target.scope.accountID
                && $0.accountTeam.appleTeamID == target.scope.teamID && folded($0.resourceID.rawValue) != manager
        }
        return [.documents, .library] + groups.sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }.map(BackupDataRoot.appGroup)
    }

    public func inspect(
        _ receipt: HelperReceipt, plan: BackupPlan, configuration: M12BackupConfiguration,
        managerGroup: AccountTeamResourceID
    ) async throws -> VerifiedCandidate {
        try checkpoint(plan)
        let allowed = Set(Self.roots(for: plan.target, managerGroup: managerGroup))
        let planned = Set(plan.request.roots)
        guard plan.request.kind == .manual || plan.request.kind == .deactivate,
              planned.isSubset(of: allowed),
              configuration.scope.identity.installationID == plan.scope.installationID,
              configuration.revision == plan.selection.configurationRevision,
              receipt.operation == plan.operation, receipt.scope == plan.scope, receipt.generations == plan.generations,
              receipt.helperNonce == plan.helperNonce, receipt.backupID.recordID == plan.reservedBackupRecordID else {
            throw failure(.staleGeneration, plan)
        }

        let evidence: Readback
        do {
            try await revalidate(plan)
            try checkpoint(plan)
            evidence = try await read(plan, receipt)
            try checkpoint(plan)
            try await revalidate(plan)
            try checkpoint(plan)
        } catch {
            try checkpoint(plan)
            if let typed = error as? Failure, typed.operationID == plan.operation.operationID,
               typed.attemptID == plan.operation.attemptID, typed.scope == plan.scope { throw typed }
            throw failure(.unavailable, plan)
        }

        let maximum = Int(ArchivePolicy.maximumEntries)
        guard evidence.manifestArtifact == receipt.manifestReceipt,
              evidence.capturedRoots.count == planned.count, Set(evidence.capturedRoots) == planned,
              evidence.entries.count <= maximum, evidence.omissions.count <= maximum - evidence.entries.count else {
            throw failure(.integrityFailure, plan)
        }
        var paths: [BackupDataRoot: Set<String>] = [:]
        for entry in evidence.entries {
            try checkpoint(plan)
            guard planned.contains(entry.root), paths[entry.root, default: []].insert(Self.folded(entry.path.rawValue)).inserted,
                  !Self.isPolicyExcluded(entry.root, entry.path) else { throw failure(.integrityFailure, plan) }
        }

        var omittedBytes: UInt64 = 0
        var exclusions: [BackupExclusion] = []
        var skipped: [BackupSkippedEntry] = []
        var omittedPaths: [BackupDataRoot: Set<String>] = [:]
        for row in evidence.omissions {
            try checkpoint(plan)
            let path = Self.folded(row.path.rawValue)
            guard planned.contains(row.root), !paths[row.root, default: []].contains(path),
                  omittedPaths[row.root, default: []].insert(path).inserted else { throw failure(.integrityFailure, plan) }
            let (total, overflow) = omittedBytes.addingReportingOverflow(row.byteCount ?? 0)
            guard !overflow else { throw failure(.integrityFailure, plan) }
            omittedBytes = total
            switch row.reason {
            case .hidden, .inbox:
                let matches = row.reason == .hidden
                    ? row.path.rawValue.split(separator: "/").last?.hasPrefix(".") == true
                    : row.root == .documents && row.path.rawValue == "Inbox"
                guard matches else { throw failure(.integrityFailure, plan) }
                exclusions.append(.init(root: row.root, path: row.path, reason: .ownerPolicy))
            case .locked, .unreadable:
                skipped.append(.init(root: row.root, path: row.path, reason: .permissionDenied))
            case .unsafeLink:
                skipped.append(.init(root: row.root, path: row.path, reason: .unsafeLink))
            case .unsupportedType:
                skipped.append(.init(root: row.root, path: row.path, reason: .unsupportedType))
            }
        }
        for entry in evidence.entries {
            try checkpoint(plan)
            var path = Self.folded(entry.path.rawValue)[...]
            while let separator = path.lastIndex(of: "/") {
                path = path[..<separator]
                guard !omittedPaths[entry.root, default: []].contains(String(path)) else {
                    throw failure(.integrityFailure, plan)
                }
            }
        }
        let digest = evidence.manifestArtifact.id.digest.digest
        let manifest = try BackupManifest(plan: plan, receipt: receipt, capturedAt: evidence.capturedAt,
            operatingSystemVersion: evidence.operatingSystemVersion, profileMappingRevision: evidence.profileMappingRevision,
            groupMappingRevision: evidence.groupMappingRevision, capturedRoots: evidence.capturedRoots,
            exclusions: exclusions, skippedEntries: skipped, entries: evidence.entries,
            completeness: evidence.omissions.isEmpty ? .complete : .incomplete,
            integrityEvidence: .init(level: .cryptographicallyVerified, expectedDigest: receipt.backupID.manifestDigest.digest,
                                     actualDigest: digest))
        return VerifiedCandidate(manifest: manifest, omissions: evidence.omissions, knownOmittedBytes: omittedBytes,
            mayOfferIncompleteCandidate: !evidence.omissions.isEmpty && (skipped.isEmpty || configuration.skipNonCopyableBackupFiles))
    }

    private static func isPolicyExcluded(_ root: BackupDataRoot, _ path: BackupRelativePath) -> Bool {
        let components = path.rawValue.split(separator: "/")
        return components.contains { $0.hasPrefix(".") } || (root == .documents && components.first == "Inbox")
    }

    private static func folded(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func checkpoint(_ plan: BackupPlan) throws {
        if Task.isCancelled { throw failure(.cancelled, plan) }
        guard !plan.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, plan) }
    }

    private func failure(_ code: FailureCode, _ plan: BackupPlan) -> Failure {
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .artifact
        return Failure(classification: .init(domain: domain, code: code, phase: .verified, retry: .never,
            effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
    }
}
