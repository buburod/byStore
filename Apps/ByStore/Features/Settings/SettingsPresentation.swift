import Combine
import Dispatch
import Foundation
import ByStoreDomain
import ByStoreWorkflows

struct SettingsConfigurationAccess: Sendable {
    let scope: SettingScope
    let configuration: any ConfigurationPort
    let schema: SettingSchema
}

typealias SettingsConfigurationLoader = @Sendable () async throws -> SettingsConfigurationAccess
typealias SettingsChangeDecision = @MainActor @Sendable (
    DecisionRequest, IdentityDecisionScene, IdentityDecisionValidity
) async throws -> DecisionAnswer

struct SettingsPreferenceRow: Identifiable, Equatable, Sendable {
    enum Group: Equatable, Sendable { case visibility, logging, operation }
    let id: SettingID
    let title: String
    let group: Group
    let isOn: Bool
    let defaultValue: Bool
}

struct SettingsSavedPreferences: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: ConfigSnapshotID
    let rows: [SettingsPreferenceRow]
    let compatibility: [UnconsumedCompatibilitySetting]
    let otherCompatibilityCount: Int
    let visibility: DiagnosticFeatureVisibility

    var showsDeveloperOptions: Bool { visibility.showsDeveloperOptions }
    var operationsLoggingEnabled: Bool {
        rows.first { $0.id.rawValue == M18Settings.verboseOperationsLoggingSettingID }?.isOn ?? false
    }

    var description: String { "SettingsSavedPreferences(<redacted>)" }
    var debugDescription: String { description }

    static func read(from access: SettingsConfigurationAccess, snapshot: ConfigSnapshot) async throws -> Self {
        guard access.scope.kind == .global, snapshot.scope == access.scope else {
            throw settingsFailure(.staleGeneration)
        }
        let preferences = try M18GlobalConfiguration(snapshot: snapshot, expectedScope: access.scope,
                                                      expectedRevision: snapshot.revision)
        let compatibility = try await UnconsumedCompatibilitySettings.inspect(
            configuration: access.configuration, expectedScope: access.scope, expectedRevision: snapshot.revision)
        try Task.checkCancellation()
        guard compatibility.sourceSnapshot.id == snapshot.id else { throw settingsFailure(.staleGeneration) }

        let canonicalDescriptors = try M18Settings.configurationRegistry()
        let visibility = DiagnosticFeatureVisibility(configuration: preferences)
        func row(_ id: SettingID, _ title: String, _ group: SettingsPreferenceRow.Group,
                 _ isOn: Bool) throws -> SettingsPreferenceRow {
            guard let descriptor = canonicalDescriptors.descriptor(for: id),
                  access.schema.registry.descriptor(for: id) == descriptor, !descriptor.isSensitive,
                  case .value(let value) = descriptor.effectiveDefault,
                  let defaultValue = value.booleanValue else { throw settingsFailure(.integrityFailure) }
            return SettingsPreferenceRow(id: id, title: title, group: group, isOn: isOn, defaultValue: defaultValue)
        }

        let main: [(String, String, SettingsPreferenceRow.Group, Bool)] = [
            (M18Settings.debugModeSettingID, String(localized: "Show developer options"), .visibility,
             visibility.showsDeveloperOptions),
            (M18Settings.rotateLogsOnStartupSettingID, String(localized: "Rotate logs on startup"), .logging,
             preferences.isRotateLogsOnStartupEnabled),
            (M18Settings.verboseOperationsLoggingSettingID, String(localized: "Verbose operations logging"), .logging,
             preferences.isVerboseOperationsLoggingEnabled),
            (M18Settings.altSignVerboseLoggingSettingID, String(localized: "Verbose signing logs"), .logging,
             preferences.isAltSignVerboseLoggingEnabled),
            (M18Settings.sideStoreVerboseLoggingSettingID, String(localized: "Verbose app logs"), .logging,
             preferences.isSideStoreVerboseLoggingEnabled),
            (M18Settings.minimuxerVerboseLoggingSettingID, String(localized: "Verbose device connection logs"), .logging,
             preferences.isMinimuxerVerboseLoggingEnabled),
            (M18Settings.altWidgetVerboseLoggingSettingID, String(localized: "Verbose widget logs"), .logging,
             preferences.isAltWidgetVerboseLoggingEnabled),
        ]
        let operations = try LoggingSettings.configurationDescriptors().map { descriptor in
            guard let alias = descriptor.aliases.first, alias.hasPrefix("Step_"),
                  let step = M18OperationLoggingStep(rawValue: String(alias.dropFirst(5))) else {
                throw settingsFailure(.integrityFailure)
            }
            return try row(descriptor.id, step.settingsTitle, .operation, preferences.operationLogging.enabledSteps.contains(step))
        }
        let rows = try main.map { try row(SettingID($0.0), $0.1, $0.2, $0.3) }
        return Self(id: snapshot.id, rows: rows + operations, compatibility: compatibility.settings,
                    otherCompatibilityCount: compatibility.unrelatedCompatibilityEntryCount, visibility: visibility)
    }
}

enum SettingsCompatibilityStatus: Equatable {
    case notRead, reading, unavailable, needsReadback, unused, retained
}

enum SettingsPreferenceEdit {
    case set(SettingID, Bool)
    case resetLogging
}

struct SettingsReview: Identifiable, Equatable {
    struct Change: Identifiable, Equatable {
        let id: SettingID
        let title: String
        let before: Bool
        let after: Bool
    }

    let id: UUID
    let changes: [Change]
}

enum SettingsPresentationStatus: Equatable {
    case failed(FailureCode)
    case saved
    case savedNeedsReload
    case noChanges

    var message: String {
        switch self {
        case .saved: String(localized: "Preferences saved.")
        case .savedNeedsReload: String(localized: "Preferences saved. Reload to check the latest values.")
        case .noChanges: String(localized: "The saved preferences already match.")
        case .failed(.userRejected), .failed(.cancelled): String(localized: "Change cancelled.")
        case .failed(.deadlineExceeded): String(localized: "The review expired. Reload the current settings before continuing.")
        case .failed(.staleGeneration): String(localized: "The saved settings or active scene changed. Reload and review them.")
        case .failed(.unknownOutcome), .failed(.partialEffect): String(localized: "The result needs verification. Reload the saved settings.")
        case .failed(.invalidInput): String(localized: "This change was rejected. Check the setting and try again.")
        case .failed(.persistenceFailure): String(localized: "The settings could not be saved.")
        case .failed(.unavailable): String(localized: "Settings are unavailable. Unlock the device or finish startup, then reload.")
        case .failed: String(localized: "The settings operation could not be completed.")
        }
    }
}

private struct SettingsMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private func settingsFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(domain: .configuration, code: code, phase: .validating,
            retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability))
}

/// Holds only scene-local review state. Writes use the existing M02 preview, decision and CAS.
@MainActor
final class SettingsPresentation: ObservableObject {
    @Published private(set) var saved: SettingsSavedPreferences?
    @Published private(set) var review: SettingsReview?
    @Published private(set) var status: SettingsPresentationStatus?
    @Published private(set) var isBusy = false
    @Published private(set) var needsReadback = true

    func compatibilityStatus(for id: String) -> SettingsCompatibilityStatus {
        if needsReadback {
            if isBusy { return .reading }
            if case .failed(.unavailable) = status { return .unavailable }
            if saved != nil || status != nil { return .needsReadback }
            return .notRead
        }
        guard let saved else { return .notRead }
        return saved.compatibility.contains { $0.id.rawValue == id } ? .retained : .unused
    }

    private struct Operation {
        let id: UUID
        let scene: IdentityDecisionScene
        let validity: IdentityDecisionValidity
    }

    private struct PendingReview {
        let plan: ChangePlan
        let origin: IdentityDecisionScene
        let deadline: MonotonicDeadline
        let expiresAt: Date
    }

    private let load: SettingsConfigurationLoader
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private let decide: SettingsChangeDecision
    private let clock: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock
    private var access: SettingsConfigurationAccess?
    private var pending: PendingReview?
    private var operation: Operation?
    private var committing = false

    init(load: @escaping SettingsConfigurationLoader, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
         decide: @escaping SettingsChangeDecision, clock: (any MonotonicClock)? = nil,
         wallClock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()) {
        self.load = load
        self.scene = scene
        self.decide = decide
        self.clock = clock ?? SettingsMonotonicClock()
        self.wallClock = wallClock
    }

    var canEdit: Bool { saved != nil && !needsReadback && !isBusy && review == nil }

    func suspend() {
        operation?.validity.invalidate()
        needsReadback = true
        review = nil
        pending = nil

        // A submitted writer may still commit. Keep edits and reloads fenced until it settles.
        guard !committing else { return }
        operation = nil
        isBusy = false
    }

    func discardReview() {
        guard !isBusy else { return }
        review = nil
        pending = nil
    }

    func reload() async {
        guard !isBusy else { return }
        discardReview()
        needsReadback = true
        guard let origin = begin() else { return }
        defer { finish(origin) }
        do {
            try check(origin)
            let authority = try await load()
            try check(origin)
            let snapshot = try await authority.configuration.snapshot(authority.scope)
            try check(origin)
            let value = try await SettingsSavedPreferences.read(from: authority, snapshot: snapshot)
            try check(origin)
            access = authority
            saved = value
            needsReadback = false
            status = nil
        } catch { present(error, origin) }
    }

    func previewDeveloperOptionsGesture() async {
        guard canEdit, let saved,
              let row = saved.rows.first(where: { $0.id.rawValue == M18Settings.debugModeSettingID }) else { return }
        await preview(.set(row.id, !saved.showsDeveloperOptions))
    }

    func preview(_ edit: SettingsPreferenceEdit) async {
        guard canEdit, let access, let saved, let origin = begin() else { return }
        defer { finish(origin) }
        do {
            let requested: [(SettingsPreferenceRow, SettingChangeAction)]
            switch edit {
            case .set(let id, let value):
                guard let row = saved.rows.first(where: { $0.id == id }) else { throw settingsFailure(.invalidInput) }
                requested = [(row, .set(SettingValue(boolean: value)))]
            case .resetLogging:
                requested = saved.rows.filter { $0.group != .visibility }.map { ($0, .reset) }
            }
            let changes = requested.map { row, action in
                SettingChange(identity: SettingIdentity(id: row.id, scope: access.scope), action: action)
            }
            let deadline = try MonotonicDeadline.after(nanoseconds: 45_000_000_000, using: clock)
            let expiresAt = wallClock.now().addingTimeInterval(45)
            let context = try FrozenContext(operationID: OperationID(UUID()), scope: access.scope.identity,
                                            configurationRevision: saved.id.revision, generations: ContextGenerations(),
                                            deadline: OperationDeadline(instant: expiresAt), interactionPolicy: .foreground)
            let draft = try ConfigDraft(scope: access.scope, baseSnapshotID: saved.id, context: context, changes: changes)
            let plan = try await access.configuration.preview(draft, expectedRevision: saved.id.revision.rawValue)
            try check(origin)
            guard !deadline.isExpired(at: clock.now()), wallClock.now() < expiresAt else {
                throw settingsFailure(.deadlineExceeded)
            }
            guard plan.scope == access.scope, plan.baseSnapshotID == saved.id,
                  plan.validation.context == context, plan.validation.changes == changes,
                  plan.validation.isValid, plan.validation.affectedOwners.isSubset(of: [.diagnostics]),
                  plan.providerRegistryCandidate == nil, plan.validation.applicationLaunchStateCandidate == nil else {
                throw settingsFailure(.integrityFailure)
            }
            let effective = plan.validation.effectiveChangeIDs
            guard effective.isSubset(of: Set(requested.map { $0.0.id })) else { throw settingsFailure(.integrityFailure) }
            let display = requested.compactMap { row, action -> SettingsReview.Change? in
                guard effective.contains(row.id) else { return nil }
                let after: Bool
                switch action {
                case .set(let value): after = value.booleanValue ?? row.isOn
                case .reset: after = row.defaultValue
                }
                return SettingsReview.Change(id: row.id, title: row.title, before: row.isOn, after: after)
            }
            guard !display.isEmpty else { status = .noChanges; return }
            guard plan.requiresExplicitAuthorization else { throw settingsFailure(.integrityFailure) }
            pending = PendingReview(plan: plan, origin: origin.scene, deadline: deadline, expiresAt: expiresAt)
            review = SettingsReview(id: plan.id, changes: display)
        } catch { present(error, origin) }
    }

    func save(reviewID: UUID) async {
        guard !needsReadback, !isBusy, let access, let pending,
              review?.id == reviewID, pending.plan.id == reviewID else { return }
        guard let origin = begin() else { discardReview(); return }
        defer { finish(origin) }
        do {
            try check(origin, pending: pending)
            let plan = pending.plan
            let current = try await access.configuration.snapshot(access.scope)
            try check(origin, pending: pending)
            guard current.scope == access.scope, current.id == plan.baseSnapshotID else {
                throw settingsFailure(.staleGeneration)
            }
            let context = plan.validation.context
            let request = try DecisionRequest(id: DecisionID(UUID()), operationID: context.operationID,
                attemptID: AttemptID(plan.id), generations: context.generations, deadline: pending.deadline,
                choices: [.approve, .reject])
            let answer = try await decide(request, origin.scene, origin.validity)
            try check(origin, pending: pending)
            let binding = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                    generations: request.generations)
            guard let choice = try? request.validate(answer, in: binding, at: clock.now()) else {
                throw settingsFailure(.staleGeneration)
            }
            guard choice == .approve else { throw settingsFailure(.userRejected) }
            let authorization = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: answer,
                validationContext: binding, at: clock.now(), expiresAt: pending.expiresAt)
            let authorized = try plan.authorizing(authorization, at: wallClock.now())
            committing = true
            let committed = try await access.configuration.commit(authorized)
            guard committed.scope == access.scope, committed.id == plan.proposedSnapshotID else {
                throw settingsFailure(.unknownOutcome)
            }

            // This transaction is an authoritative saved preference. Owner operations and log
            // sinks have their own admission and readback.
            do {
                try check(origin)
                let value = try await SettingsSavedPreferences.read(from: access, snapshot: committed)
                try check(origin)
                saved = value
                status = .saved
            } catch {
                guard operation?.id == origin.id, origin.validity.isCurrent else { return }
                needsReadback = true
                status = .savedNeedsReload
            }
        } catch { present(error, origin) }
        if operation?.id == origin.id {
            review = nil
            self.pending = nil
        }
    }

    private func begin() -> Operation? {
        guard let active = scene() else { status = .failed(.unavailable); return nil }
        let origin = Operation(id: UUID(), scene: active, validity: IdentityDecisionValidity())
        status = nil
        operation = origin
        isBusy = true
        return origin
    }

    private func finish(_ origin: Operation) {
        guard operation?.id == origin.id else { return }
        operation = nil
        committing = false
        isBusy = false
    }

    private func check(_ origin: Operation, pending: PendingReview? = nil) throws {
        try Task.checkCancellation()
        guard operation?.id == origin.id, origin.validity.isCurrent, scene() == origin.scene else {
            throw settingsFailure(.staleGeneration)
        }
        if let pending {
            guard pending.origin == origin.scene, pending.plan.baseSnapshotID == saved?.id else {
                throw settingsFailure(.staleGeneration)
            }
            guard !pending.deadline.isExpired(at: clock.now()), wallClock.now() < pending.expiresAt else {
                throw settingsFailure(.deadlineExceeded)
            }
        }
    }

    private func present(_ error: any Error, _ origin: Operation) {
        guard operation?.id == origin.id, origin.validity.isCurrent else { return }
        let failure = error as? Failure
        let code = failure?.code ?? (error is CancellationError ? .cancelled : .unavailable)
        let uncertain = code == .unknownOutcome || code == .partialEffect
            || failure?.effectCertainty == .unknown || failure?.effectCertainty == .partial
            || (committing && failure == nil)
        if uncertain || code == .staleGeneration || code == .deadlineExceeded {
            needsReadback = true
        }
        status = .failed(uncertain && code != .partialEffect ? .unknownOutcome : code)
    }
}

private extension M18OperationLoggingStep {
    var settingsTitle: String {
        switch self {
        case .backupAppData: String(localized: "Backup App Data")
        case .cacheApp: String(localized: "Cache App")
        case .cleanStagedApp: String(localized: "Clean Staged App")
        case .deactivateApp: String(localized: "Deactivate App")
        case .downloadApp: String(localized: "Download App")
        case .exportResignedIPA: String(localized: "Export Resigned IPA")
        case .fetchProvisioningProfiles: String(localized: "Fetch Provisioning Profiles")
        case .installApp: String(localized: "Install App")
        case .markAppInactive: String(localized: "Mark App Inactive")
        case .stageBackupApp: String(localized: "Stage Backup App")
        case .changeAppIcon: String(localized: "Change App Icon")
        case .prepareAppExtensionBundleIDs: String(localized: "Prepare App Extension Bundle IDs")
        case .preflightChecks: String(localized: "Preflight Checks")
        case .refreshApp: String(localized: "Refresh App")
        case .removeApp: String(localized: "Remove App")
        case .removeBackupData: String(localized: "Remove Backup Data")
        case .removeAppExtensions: String(localized: "Remove App Extensions")
        case .resignApp: String(localized: "Resign App")
        case .restoreAppData: String(localized: "Restore App Data")
        case .sendApp: String(localized: "Send App")
        case .stageApp: String(localized: "Stage App")
        case .uninstallApp: String(localized: "Uninstall App")
        case .userCustomization: String(localized: "User Customization")
        case .verifyApp: String(localized: "Verify App")
        case .verifyCertificate: String(localized: "Verify Certificate")
        case .updateAppCertificate: String(localized: "Update App Certificate")
        case .embedSigningCert: String(localized: "Embed Signing Cert")
        case .cacheSigningCert: String(localized: "Cache Signing Cert")
        case .cacheResignedMetadata: String(localized: "Cache Resigned Metadata")
        case .patchInfoPlist: String(localized: "Patch Info Plist")
        case .createIPA: String(localized: "Create IPA")
        case .signIn: String(localized: "Sign In")
        case .backgroundRefreshApps: String(localized: "Background Refresh Apps")
        case .clearAppCache: String(localized: "Clear App Cache")
        case .enableJIT: String(localized: "Enable JIT")
        case .syncAppIDs: String(localized: "Sync App IDs")
        case .fetchSource: String(localized: "Fetch Source")
        case .scheduleExpirationWarningNotification: String(localized: "Schedule Expiration Warning Notification")
        case .injectBatchProfiles: String(localized: "Inject Batch Profiles")
        case .unknown: String(localized: "Other operations")
        }
    }
}
