import ByStoreDomain
import SwiftUI

struct BackupManagementView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: BackupManagementModel
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?

    var body: some View {
        List {
            if let target = model.visibleTarget {
                appData(target)
            } else if model.outcome == nil {
                Section("App Data") {
                    Text("Select an app on the current device to manage its backups.")
                }
            }
            if let plan = model.review {
                Section("Review \(plan.request.kind.managementTitle)") {
                    ForEach(BackupDecisionDisclosure.appData(plan.request.kind, model.reviewGeneration).details, id: \.self) {
                        Text($0)
                    }
                    DecisionOriginButton("Confirm with Backup Owner") { model.submit(plan) }.disabled(model.isBusy)
                    Button("Close Review") { model.closeReview() }
                }
            }
            if let outcome = model.outcome { originalAppRecovery(outcome) }
            accountTransfer
            if let issue = model.issue {
                Section { Text(issue.message).accessibilityIdentifier("backup-management-issue") }
            }
        }
        .navigationTitle("Backups & Transfer")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("backup-management")
        .onAppear { if scenePhase == .active { model.appear(scene: scene) } }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.appear(scene: scene) }
            else { model.disappear() }
        }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder
    private func appData(_ target: BackupManagementTarget) -> some View {
        Section("App Data") {
            Text(verbatim: target.record.key.effectiveBundleID.rawValue).privacySensitive()
            switch target.record.activity {
            case .active: Text("Active")
            case .inactive: Text("Inactive")
            case .missing: Text("App unavailable")
            case .tombstone: Text("Removed")
            }
            if !model.hasCurrentGenerations, model.generations != nil {
                Text("Last read backup information").foregroundColor(.secondary)
            }
            Button("Read Backup Generations") { model.refresh() }.disabled(model.isBusy)
            if target.record.activity == .active {
                Button("Review Backup") { model.prepare(.manual) }.disabled(!model.canPrepare(.manual))
                Button("Review Backup and Deactivation") { model.prepare(.deactivate) }.disabled(!model.canPrepare(.deactivate))
            }
        }
        ForEach(BackupGeneration.allCases) { generation in
            if let manifest = model.generations?[generation] {
                Section(generation.title) {
                    manifestSummary(manifest)
                    if model.generations?.lastGood == manifest.id {
                        Text("Last verified complete backup").foregroundColor(.secondary)
                    }
                    let kind: BackupOperationKind = target.record.activity == .inactive ? .activate : .restore
                    Button(kind == .activate ? "Review Activation from This Backup" : "Review Restore from This Backup") {
                        model.prepare(kind, generation: generation)
                    }
                    .disabled(!model.canPrepare(kind, generation: generation))
                }
            }
        }
    }

    @ViewBuilder
    private func manifestSummary(_ manifest: BackupManifest) -> some View {
        Text(manifest.completeness == .complete ? "Complete" : "Incomplete").accessibilityAddTraits(.isHeader)
        Text("\(manifest.capturedRoots.count) of \(manifest.expectedRoots.count) data locations captured")
        if !manifest.skippedEntries.isEmpty {
            Text("Skipped entries: \(manifest.skippedEntries.count)")
            ForEach(BackupSkipReason.allCases, id: \.self) { reason in
                let count = manifest.skippedEntries.count { $0.reason == reason }
                if count > 0 { Text("\(skipTitle(reason)): \(count)").foregroundColor(.secondary) }
            }
        }
        if !manifest.exclusions.isEmpty {
            Text("Excluded entries: \(manifest.exclusions.count)")
        }
    }

    private func skipTitle(_ reason: BackupSkipReason) -> String {
        switch reason {
        case .unavailable: "Unavailable"
        case .unsupportedType: "Unsupported file type"
        case .unsafeLink: "Unsafe link"
        case .quotaExceeded: "Over the size limit"
        case .permissionDenied: "Access denied"
        case .ownerExcluded: "Excluded by the backup owner"
        }
    }

    private func originalAppRecovery(_ outcome: BackupPresentationOutcome) -> some View {
        Section("Backup Operation") {
            Text(outcome.message).accessibilityIdentifier("backup-operation-status")
            if let manifest = model.reportedManifest { manifestSummary(manifest) }
            if outcome.blocksNewOperation, model.submittedPlan?.lastGoodBackup != nil {
                Text("The original operation retains its last-good backup reference.")
            }
            Button("Check Owner Status") { model.inspectOperation() }.disabled(!model.canInspectOperation)
            if model.canReviewRecovery {
                Button("Review Original App Recovery") { model.reviewOriginalAppRecovery() }
            }
            switch model.originalAppRecovery {
            case .reconcileEffects:
                Text("The backup owner must reconcile the previous transfer and verify the original app before more changes.")
            case .requireUserAction:
                Text("Follow the backup owner’s recovery instructions for the original app.")
            case .resumeLocalCheckpoint:
                Text("The owner found a saved checkpoint for the original transfer.")
            case .startNewAttempt:
                Text("The owner found no unresolved effect and requires a separately reviewed attempt.")
            case nil: EmptyView()
            }
        }
    }

    private var accountTransfer: some View {
        Section("Account Transfer") {
            switch model.accountTransfer {
            case .idle:
                if model.hasAccountTransfer {
                    Button("Choose Protected Account Transfer") { model.chooseAccountTransfer() }
                        .disabled(model.isBusy || model.outcome?.blocksNewOperation == true)
                } else {
                    Text("Protected account transfer is unavailable.")
                }
            case .review:
                Text("Review the selected transfer before preparing an account candidate.")
                DecisionOriginButton("Review with Transfer Owner") { model.stageAccountTransfer() }.disabled(model.isBusy)
                Button("Close Transfer Review") { model.closeTransferReview() }
            case .awaitingOwner:
                ProgressView("Preparing protected account candidate")
            case .staged:
                Text("The transfer is pending Apple account verification. Your current account stays in place.")
            case .recoveryRequired:
                Text("The transfer outcome needs verification. Keep the original operation for owner review.")
                if model.canInspectTransfer {
                    Button("Check Transfer with Owner") { model.inspectAccountTransfer() }
                }
            }
        }
        .accessibilityIdentifier("backup-account-transfer")
    }
}
