import ByStoreDomain

/// One owner-selected installed slot and the retained inputs for its M12 request.
struct BackupManagementTarget: Equatable, Sendable, CustomStringConvertible {
    let record: InstalledApplicationRecord
    let selection: SelectionContext
    let originalPayload: ArtifactRef
    let helper: BackupHelperIdentity
    let roots: [BackupDataRoot]

    func contains(_ manifest: BackupManifest) -> Bool {
        manifest.scope == record.scope && manifest.installedApplicationID == record.installedApplicationID
            && manifest.installedKey == record.key && manifest.originalBundleID == record.originalMainBundleID
    }

    func request(_ kind: BackupOperationKind, from manifest: BackupManifest?) throws -> BackupRequest {
        try BackupRequest(kind: kind, target: record, originalPayload: originalPayload, helper: helper,
                          roots: roots, sourceManifest: manifest)
    }

    func isSameSlot(as other: InstalledApplicationRecord) -> Bool {
        record.scope == other.scope && record.installedApplicationID == other.installedApplicationID
            && record.key == other.key && record.originalMainBundleID == other.originalMainBundleID
    }

    func matches(_ plan: BackupPlan) -> Bool {
        isSameSlot(as: plan.target) && selection.configurationRevision == plan.selection.configurationRevision
            && selection.generations == plan.generations
    }

    var description: String { "BackupManagementTarget(<redacted>)" }
}

enum BackupGeneration: String, CaseIterable, Identifiable, Sendable {
    case current, previous

    var id: Self { self }
    var title: String { self == .current ? "Current Backup" : "Previous Backup" }
}

/// IDs from M12's catalog. Last-good is explicit, even when the current manifest is incomplete.
struct BackupGenerationIDs: Sendable, CustomStringConvertible {
    let current: BackupID?
    let previous: BackupID?
    let lastGood: BackupID?

    var description: String { "BackupGenerationIDs(<redacted>)" }
}

struct BackupGenerations: Equatable, Sendable, CustomStringConvertible {
    let current: BackupManifest?
    let previous: BackupManifest?
    let lastGood: BackupID?

    subscript(_ generation: BackupGeneration) -> BackupManifest? { generation == .current ? current : previous }

    init(ids: BackupGenerationIDs, current: BackupManifest?, previous: BackupManifest?) throws {
        guard current?.id == ids.current, previous?.id == ids.previous,
              ids.current == nil || ids.current?.recordID != ids.previous?.recordID,
              ids.lastGood == nil || [current, previous].contains(where: {
                  $0?.id == ids.lastGood && $0?.completeness == .complete
              }) else { throw InstalledPresentationIssue.invalid }
        self.current = current
        self.previous = previous
        self.lastGood = ids.lastGood
    }

    var description: String { "BackupGenerations(<redacted>)" }
}

enum BackupDecisionDisclosure: Hashable, Sendable {
    case appData(BackupOperationKind, BackupGeneration?)
    case accountTransfer

    var title: String {
        switch self {
        case .appData(let kind, _): kind.managementTitle
        case .accountTransfer: "Stage Protected Account Transfer"
        }
    }

    var details: [String] {
        switch self {
        case .appData(.manual, _):
            ["The backup owner verifies the app data and reinstates the original app."]
        case .appData(.deactivate, _):
            ["The owner must verify a complete new backup before removing the app from this device."]
        case .appData(.activate, let generation), .appData(.restore, let generation):
            [generation == .previous ? "Use the previous backup and retain the current generation."
                                     : "Use the selected backup for this app on this device.",
             "Restoring app data can overwrite data in the app."]
        case .accountTransfer:
            ["Prepare a protected candidate for owner review. Your current account stays in place."]
        }
    }

    var isDestructive: Bool {
        switch self {
        case .appData(.deactivate, _), .appData(.restore, _), .appData(.activate, _): true
        default: false
        }
    }
}

extension BackupOperationKind {
    var managementTitle: String {
        switch self {
        case .manual: "Back Up App Data"
        case .deactivate: "Back Up and Deactivate"
        case .activate: "Activate and Restore"
        case .restore: "Restore App Data"
        }
    }
}

typealias BackupManagementDecision = @MainActor @Sendable (
    DecisionRequest, BackupDecisionDisclosure, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

struct BackupTransferRecoveryContext: Equatable, Sendable, CustomStringConvertible {
    let operation: OperationIdentity
    let scope: AccountTeamScope

    var description: String { "BackupTransferRecoveryContext(<redacted>)" }
}

/// M01 composition inputs. Catalog and result readbacks come from the same authoritative M12
/// implementation as the port. The protected picker supplies opaque input issued via M17.
struct BackupManagementAccess: Sendable {
    let owner: any BackupsPort
    let clock: any MonotonicClock
    let currentTarget: @MainActor @Sendable () -> BackupManagementTarget?
    let generationIDs: @Sendable (InstalledApplicationRecord) async throws -> BackupGenerationIDs
    let readResult: @Sendable (OperationIdentity) async throws -> BackupOperationResult
    let currentTransferScope: @MainActor @Sendable () -> AccountTeamScope?
    let chooseTransferInput: (@MainActor @Sendable (AccountTeamScope) async throws -> ProtectedTransferInput?)?
    let readTransferCandidate: (@Sendable (BackupTransferRecoveryContext) async throws -> AccountTransferCandidate?)?
}
