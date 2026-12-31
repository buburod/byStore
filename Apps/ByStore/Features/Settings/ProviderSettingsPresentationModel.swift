import Combine
import Dispatch
import Foundation
import ByStoreDomain
import ByStoreWorkflows

/// A context factory belongs to M01 composition. It must return a fresh immutable context for
/// the exact M02 scope and snapshot revision supplied by the editor.
typealias ProviderSettingsContextFactory = @Sendable (
    _ scope: SettingScope,
    _ snapshotID: ConfigSnapshotID
) async throws -> FrozenContext

struct ProviderSettingsPresentationDependencies: Sendable {
    let configuration: ConfigurationService
    let preparation: (any AnisettePreparationPort)?
    let decisions: any DecisionPort
    let providerScope: ProviderScope?
    let registryInstallation: InstallationID
    let registryTransfer: ProviderRegistryComposition?
    let contextForSnapshot: ProviderSettingsContextFactory
    let clock: any MonotonicClock

    init(
        configuration: ConfigurationService,
        preparation: any AnisettePreparationPort,
        decisions: any DecisionPort,
        providerScope: ProviderScope,
        contextForSnapshot: @escaping ProviderSettingsContextFactory,
        clock: any MonotonicClock = ProviderSettingsMonotonicClock()
    ) {
        self.init(configuration: configuration, preparation: preparation, decisions: decisions,
                  registryInstallation: providerScope.installationID, providerScope: providerScope,
                  contextForSnapshot: contextForSnapshot, clock: clock)
    }

    init(configuration: ConfigurationService, preparation: (any AnisettePreparationPort)? = nil,
         decisions: any DecisionPort, registryInstallation: InstallationID, providerScope: ProviderScope? = nil,
         registryTransfer: ProviderRegistryComposition? = nil,
         contextForSnapshot: @escaping ProviderSettingsContextFactory, clock: any MonotonicClock) {
        self.configuration = configuration
        self.preparation = preparation
        self.decisions = decisions
        self.providerScope = providerScope
        self.registryInstallation = registryInstallation
        self.registryTransfer = registryTransfer
        self.contextForSnapshot = contextForSnapshot
        self.clock = clock
    }

    func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        if let registryTransfer { return try await registryTransfer.observeRegistry() }
        guard let preparation else { throw registryCompositionFailure(.unavailable) }
        return try await preparation.observeRegistry()
    }

    func refreshRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryObservation {
        if let registryTransfer { return try await registryTransfer.refreshRegistry(expected: expected, deadline: deadline) }
        guard let preparation else { throw registryCompositionFailure(.unavailable) }
        return try await preparation.refreshRegistry(expected: expected, deadline: deadline)
    }
}

private struct ProviderSettingsMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

struct ProviderSettingsFieldPresentation: Identifiable, Equatable {
    let field: ConfigurationEditorField
    let settingID: String
    let title: String
    let value: String?
    var id: String { settingID }
}

@MainActor
struct ProviderSettingsRegistryRowActions {
    let name: @MainActor () -> String
    let setName: @MainActor (String) -> Void
    let endpoint: @MainActor () -> String
    let setEndpoint: @MainActor (String) -> Void
    let isHidden: @MainActor () -> Bool
    let setHidden: @MainActor (Bool) -> Void
    let remove: @MainActor () -> Void
}

@MainActor
struct ProviderSettingsEditorActions {
    let viewMode: @MainActor () -> ConfigurationEditorViewMode
    let setViewMode: @MainActor (ConfigurationEditorViewMode) -> Void
    let interactiveValue: @MainActor (String) -> String
    let setInteractiveValue: @MainActor (String, String) -> Void
    let resetInteractiveValue: @MainActor (String) -> Void
    let applyInteractiveEdits: @MainActor () -> Void
    let rawJSONText: @MainActor () -> String
    let setRawJSONText: @MainActor (String) -> Void
    let decodeRawJSON: @MainActor () -> Void
    let importRawJSON: @MainActor () -> Void
    let save: @MainActor () -> Void
    let reload: @MainActor () -> Void
    let previewProviderChange: @MainActor () -> Void
}

private struct ProviderSettingsEditorCallbackContext {
    let lifetimeID: UUID
    let selectionID: UUID?
    let editorPresentationID: UUID?
    let candidateID: UUID?
    let scope: SettingScope
    let baseSnapshotID: ConfigSnapshotID
    let viewMode: ConfigurationEditorViewMode
}

@MainActor
struct ProviderSettingsRegistryActions {
    let add: @MainActor (String, String) -> Bool
    let refresh: @MainActor () -> Void
    let stageRefreshed: @MainActor () -> Void
    let save: @MainActor () -> Void
    let discard: @MainActor () -> Void
}

private struct ProviderSettingsRegistryCallbackContext {
    let lifetimeID: UUID
    let observationID: UUID?
    let observation: ProviderRegistryObservation?
    let registryID: ConfigSnapshotID?
    let draftID: UUID
}

private struct ProviderSettingsPendingProviderSwitch {
    let id: UUID
    let row: ProviderRegistryEntry
    let registryID: ConfigSnapshotID
    let registryObservationID: UUID
    let presentationID: UUID
}

/// M01 view model. It holds only presentation candidates and exact owner reads; M02 and M04
/// remain the authorities for saved configuration, consent, runtime eligibility, drain and activation.
@MainActor
final class ProviderSettingsPresentationModel: ObservableObject {
    @Published private(set) var registryObservation: ProviderRegistryObservation?
    @Published private(set) var registryUnavailable = false
    @Published private(set) var registryDraft: [ProviderRegistryEntry] = []
    @Published private(set) var registryNameEdits: [UUID: String] = [:]
    @Published private(set) var registryEndpointEdits: [UUID: String] = [:]
    @Published private(set) var registryHiddenEdits: [UUID: Bool] = [:]
    @Published private(set) var registryDraftBaseID: ConfigSnapshotID?
    @Published private(set) var registryDraftStale = false
    @Published private(set) var registryMessage: String?
    @Published private(set) var registryBusy = false

    @Published private(set) var selectedRowID: UUID?
    @Published private(set) var runtimeStatus: ProviderRuntimeStatus?
    @Published private(set) var runtimeMessage: String?
    @Published private(set) var editorState: ConfigurationEditorSessionState?
    @Published private(set) var editorFields: [ProviderSettingsFieldPresentation] = []
    @Published private(set) var rawJSONBuffer = ""
    @Published private(set) var rawJSONNeedsValidation = false
    @Published private(set) var pendingInteractiveValues: [String: String] = [:]
    @Published private(set) var pendingResetFields: Set<String> = []
    @Published private(set) var editorStale = false
    @Published private(set) var editorRecoveryRequired = false
    @Published private(set) var editorCurrentRevision: ConfigurationRevision?
    @Published private(set) var editorObservationUnavailable = false
    @Published private(set) var editorMessage: String?
    @Published private(set) var editorBusy = false
    @Published private(set) var pendingDiscardRowID: UUID?

    @Published private(set) var transitionPreview: ProviderTransitionPreview?
    @Published private(set) var transitionState: ProviderTransitionState?
    @Published private(set) var transitionBusy = false
    @Published private(set) var transitionMessage: String?

    private let dependencies: ProviderSettingsPresentationDependencies
    private var lifetimeID = UUID()
    private var registryObservationID: UUID?
    private var configurationObservationID: UUID?
    private var registryDraftID = UUID()
    private var registryInputID = UUID()
    private var pendingProviderSwitch: ProviderSettingsPendingProviderSwitch?
    private var transitionPreviewActionID: UUID?
    private var registryObservationTask: Task<Void, Never>?
    private var configurationObservationTask: Task<Void, Never>?
    private var registryRefreshID: UUID?
    private var selectionRequestID: UUID?
    private var editorSession: ConfigurationEditorSession?
    private var editorBaseSnapshotID: ConfigSnapshotID?
    private var editorPresentationID = UUID()
    private var editorCandidateID = UUID()
    private var editorInputID = UUID()
    private var editorOperationID: UUID?
    private var transitionRequestID: UUID?
    private var transitionSubmissionInFlight = false
    private var registryBaseRows: [ProviderRegistryEntry] = []

    init(dependencies: ProviderSettingsPresentationDependencies) {
        self.dependencies = dependencies
    }

    deinit {
        registryObservationTask?.cancel()
        configurationObservationTask?.cancel()
    }

    var savedRows: [ProviderRegistryEntry] { registryObservation?.savedRows.entries ?? [] }
    var refreshedRows: [ProviderRegistryEntry]? { registryObservation?.lastGood?.rows.entries }
    var hasCurrentRefreshedCandidate: Bool {
        guard let observation = registryObservation, let candidate = observation.lastGood else { return false }
        return candidate.registryID == observation.savedID
    }
    var hasRegistryEdits: Bool {
        registryDraft != registryBaseRows || !registryNameEdits.isEmpty
            || !registryEndpointEdits.isEmpty || !registryHiddenEdits.isEmpty
    }
    var canSaveRegistry: Bool {
        hasRegistryEdits && !registryBusy && !transitionBusy && !registryDraftStale
            && registryDraftBaseID != nil && fileReview == nil
    }
    @Published private(set) var fileReview: ProviderRegistryImportReview?
    @Published private(set) var uncertainFilePlan: ChangePlan?
    var canImportRegistry: Bool {
        dependencies.registryTransfer != nil && registryObservation != nil
            && !registryBusy && !transitionBusy && !hasRegistryEdits && fileReview == nil
    }
    var canSaveFileReview: Bool {
        guard !registryBusy, let fileReview else { return false }
        return uncertainFilePlan != nil || registryObservation?.savedID == fileReview.plan.baseSnapshotID
    }
    var canSelectRuntimeProvider: Bool { dependencies.providerScope != nil && dependencies.preparation != nil }
    var hasEditorEdits: Bool {
        editorState?.changePlan.validation.effectiveChangeIDs.isEmpty == false
    }
    var hasUnvalidatedEditorInput: Bool {
        if editorState?.viewMode == .rawJSON { return rawJSONNeedsValidation }
        return Self.fieldContracts.contains { contract in
            pendingResetFields.contains(contract.settingID)
                || pendingInteractiveValues[contract.settingID] != nil
        }
    }
    var canSaveEditor: Bool {
        editorState != nil && hasEditorEdits && !hasUnvalidatedEditorInput
            && editorState?.isClosed == false && !editorBusy && !editorStale && !editorRecoveryRequired
    }
    var canSubmitProviderTransition: Bool {
        guard !transitionBusy, transitionPreviewActionID != nil,
              let preview = transitionPreview else { return false }
        return transitionPreviewIsCurrent(preview)
    }
    var editorInputDisabled: Bool {
        editorBusy || editorStale || editorRecoveryRequired || transitionSubmissionInFlight
            || editorState?.isClosed != false
    }

    var serverListRefreshDescription: String {
        guard let observation = registryObservation else {
            return "Server-list status is unavailable until M04 provides an observation."
        }
        return Self.refreshDescription(observation.refresh)
    }

    func appear() async {
        let expectedLifetime = lifetimeID
        let registrationID = UUID()
        registryObservationID = registrationID
        registryUnavailable = false
        registryObservationTask?.cancel()
        registryObservationTask = nil
        do {
            if let transfer = dependencies.registryTransfer,
               let (review, plan) = await transfer.uncertainImport(),
               isCurrent(expectedLifetime), registryObservationID == registrationID {
                fileReview = review
                uncertainFilePlan = plan
            }
            let stream = try await dependencies.observeRegistry()
            guard isCurrent(expectedLifetime), registryObservationID == registrationID,
                  !Task.isCancelled else { return }
            registryObservationTask = Task { @MainActor [weak self] in
                for await value in stream {
                    guard !Task.isCancelled, let self,
                          self.isCurrent(expectedLifetime),
                          self.registryObservationID == registrationID else { return }
                    self.receive(value, lifetimeID: expectedLifetime, registrationID: registrationID)
                }
                self?.registryStreamEnded(lifetimeID: expectedLifetime, registrationID: registrationID)
            }
        } catch {
            guard isCurrent(expectedLifetime), registryObservationID == registrationID,
                  !Task.isCancelled else { return }
            registryUnavailable = true
            registryMessage = Self.message(for: error)
        }
    }

    /// Dismissal detaches read subscriptions. A submitted owner transition is deliberately not
    /// cancelled here; its M04 owner owns the effect and reconciliation lifetime.
    func disappear() {
        lifetimeID = UUID()
        registryObservationID = UUID()
        configurationObservationID = UUID()
        registryObservationTask?.cancel()
        registryObservationTask = nil
        configurationObservationTask?.cancel()
        configurationObservationTask = nil
        selectionRequestID = nil
        // An in-flight M02 save may already have crossed its durable boundary. Keep its
        // operation fence until it reports the saved or recovery-required result. Read-only
        // operations observe the changed lifetime and return without publishing a projection.
        pendingProviderSwitch = nil
        pendingDiscardRowID = nil
        transitionPreviewActionID = nil
        if !transitionSubmissionInFlight {
            transitionRequestID = UUID()
            transitionPreview = nil
            transitionPreviewActionID = nil
            transitionBusy = false
        }
        runtimeStatus = nil
        if !registryBusy { discardFileReview() }
    }

    func refreshServerList() {
        guard !registryBusy, fileReview == nil, let observation = registryObservation,
              let observationID = registryObservationID else { return }
        let requestID = UUID()
        registryRefreshID = requestID
        registryBusy = true
        registryMessage = "Checking for an owner-provided server-list result. The saved registry remains available offline."
        let dependencies = self.dependencies
        let expected = observation.savedID
        let clock = dependencies.clock
        let lifetime = lifetimeID
        let expectedObservationID = observationID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.registryRefreshID == requestID {
                    self.registryBusy = false
                    self.registryRefreshID = nil
                }
            }
            let result: Result<ProviderRegistryObservation, any Error>
            do {
                let deadline = try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: clock)
                result = .success(try await dependencies.refreshRegistry(expected: expected, deadline: deadline))
            } catch {
                result = .failure(error)
            }
            guard let self, self.isCurrent(lifetime), self.registryRefreshID == requestID,
                  self.registryObservationID == expectedObservationID else { return }
            self.registryBusy = false
            self.registryRefreshID = nil
            switch result {
            case .success(let value):
                self.receive(value, lifetimeID: lifetime, registrationID: expectedObservationID)
                self.registryMessage = value.lastGood == nil
                    ? Self.refreshDescription(value.refresh)
                    : "A server-list result is available for review. It has not changed the saved registry."
            case .failure(let error):
                self.registryMessage = Self.message(for: error)
            }
        }
    }

    func stageRefreshedServerList() {
        guard fileReview == nil, let observation = registryObservation,
              let candidate = observation.lastGood,
              candidate.registryID == observation.savedID,
              !registryDraftStale else {
            registryMessage = "The retrieved list is stale. Refresh it before reviewing it."
            return
        }
        registryDraftBaseID = observation.savedID
        registryDraftID = UUID()
        registryBaseRows = observation.savedRows.entries
        registryDraft = candidate.rows.entries
        invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
        registryNameEdits = [:]
        registryEndpointEdits = [:]
        registryHiddenEdits = [:]
        registryMessage = "The retrieved list is staged as an unsaved M02 candidate. Review it and save explicitly."
    }

    func addRegistryEntry(name: String, endpointText: String) {
        guard !registryBusy, fileReview == nil, let observation = registryObservation else { return }
        do {
            let endpoint = try ProviderRegistryEndpoint(endpointText)
            let entry = try ProviderRegistryEntry.new(name: name, endpoint: endpoint)
            var candidate = registryDraft
            candidate.append(entry)
            _ = try ProviderRegistrySnapshot(entries: candidate)
            if registryDraftBaseID == nil {
                registryDraftBaseID = observation.savedID
                registryBaseRows = observation.savedRows.entries
                registryDraft = registryBaseRows
                candidate = registryDraft + [entry]
            }
            registryDraft = candidate
            registryDraftID = UUID()
            invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            registryMessage = "Provider is staged. It is not selected or trusted by being listed."
        } catch {
            registryMessage = Self.message(for: error)
        }
    }

    func updateRegistryEntry(
        id: UUID, name: String, endpointText: String, isHidden: Bool
    ) {
        guard !registryBusy, fileReview == nil, let index = registryDraft.firstIndex(where: { $0.id == id }) else { return }
        do {
            let endpoint = try ProviderRegistryEndpoint(endpointText)
            let replacement = try ProviderRegistryEntry(
                id: id, name: name, endpoint: endpoint, isHidden: isHidden
            )
            var candidate = registryDraft
            candidate[index] = replacement
            _ = try ProviderRegistrySnapshot(entries: candidate)
            registryDraft = candidate
            registryDraftID = UUID()
            invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            registryNameEdits.removeValue(forKey: id)
            registryEndpointEdits.removeValue(forKey: id)
            registryHiddenEdits.removeValue(forKey: id)
            registryMessage = "Registry edit is staged and has not activated a provider."
        } catch {
            registryMessage = Self.message(for: error)
        }
    }

    func registryActions() -> ProviderSettingsRegistryActions {
        let context = ProviderSettingsRegistryCallbackContext(
            lifetimeID: lifetimeID,
            observationID: registryObservationID,
            observation: registryObservation,
            registryID: registryObservation?.savedID,
            draftID: registryDraftID
        )
        let inputID = registryInputID
        return ProviderSettingsRegistryActions(
            add: { [weak self] name, endpoint in
                guard let self, self.registryCallbackIsCurrent(context, expectedInputID: inputID) else { return false }
                let priorDraftID = self.registryDraftID
                self.addRegistryEntry(name: name, endpointText: endpoint)
                return self.registryDraftID != priorDraftID
            },
            refresh: { [weak self] in
                guard let self, self.registryCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.refreshServerList()
            },
            stageRefreshed: { [weak self] in
                guard let self, self.registryCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.stageRefreshedServerList()
            },
            save: { [weak self] in
                guard let self, self.registryCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.saveRegistry()
            },
            discard: { [weak self] in
                guard let self, self.registryCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.discardRegistryEdits()
            }
        )
    }

    private func registryCallbackIsCurrent(
        _ context: ProviderSettingsRegistryCallbackContext,
        expectedInputID: UUID
    ) -> Bool {
        guard let observationID = context.observationID,
              let registryID = context.registryID,
              isCurrent(context.lifetimeID),
              registryObservationID == observationID,
              registryObservation == context.observation,
              registryObservation?.savedID == registryID,
              registryDraftID == context.draftID,
              registryInputID == expectedInputID else { return false }
        return true
    }

    func registryRowActions(for row: ProviderRegistryEntry) -> ProviderSettingsRegistryRowActions? {
        guard let observation = registryObservation,
              let observationID = registryObservationID,
              let baseID = registryDraftBaseID,
              baseID == observation.savedID,
              registryDraft.contains(where: { $0 == row }) else { return nil }
        let lifetime = lifetimeID
        let draftID = registryDraftID
        return ProviderSettingsRegistryRowActions(
            name: { [weak self] in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return row.name }
                return self.registryNameEdits[row.id] ?? row.name
            },
            setName: { [weak self] value in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return }
                self.registryNameEdits[row.id] = value
                self.registryInputID = UUID()
                self.invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            },
            endpoint: { [weak self] in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return row.endpoint.canonicalASCII }
                return self.registryEndpointEdits[row.id] ?? row.endpoint.canonicalASCII
            },
            setEndpoint: { [weak self] value in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return }
                self.registryEndpointEdits[row.id] = value
                self.registryInputID = UUID()
                self.invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            },
            isHidden: { [weak self] in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return row.isHidden }
                return self.registryHiddenEdits[row.id] ?? row.isHidden
            },
            setHidden: { [weak self] value in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return }
                self.registryHiddenEdits[row.id] = value
                self.registryInputID = UUID()
                self.invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            },
            remove: { [weak self] in
                guard let self, self.registryRowIsCurrent(
                    row, baseID: baseID, observationID: observationID, draftID: draftID, lifetime: lifetime
                ) else { return }
                self.registryDraft.removeAll { $0.id == row.id }
                self.registryNameEdits.removeValue(forKey: row.id)
                self.registryEndpointEdits.removeValue(forKey: row.id)
                self.registryHiddenEdits.removeValue(forKey: row.id)
                self.registryDraftID = UUID()
                self.invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
            }
        )
    }

    private func registryRowIsCurrent(
        _ row: ProviderRegistryEntry,
        baseID: ConfigSnapshotID,
        observationID: UUID,
        draftID: UUID,
        lifetime: UUID
    ) -> Bool {
        isCurrent(lifetime) && registryObservationID == observationID
            && registryObservation?.savedID == baseID && registryDraftBaseID == baseID
            && registryDraftID == draftID && !registryDraftStale && !registryBusy
            && registryDraft.contains(where: { $0 == row })
    }

    func discardRegistryEdits() {
        guard !registryBusy, fileReview == nil, let observation = registryObservation else { return }
        registryDraftBaseID = observation.savedID
        registryDraftID = UUID()
        registryBaseRows = observation.savedRows.entries
        registryDraft = observation.savedRows.entries
        invalidateTransitionPreview(message: "The registry candidate changed; preview the provider transition again.")
        registryNameEdits = [:]
        registryEndpointEdits = [:]
        registryHiddenEdits = [:]
        registryDraftStale = false
        registryMessage = "Unsaved registry edits were discarded."
    }

    func prepareOrdinaryRegistryExport() async -> ProviderRegistryJSON? {
        guard let observed = registryObservation, let scope = try? SettingScope(identity: observed.savedID.scope) else { return nil }
        let lifetime = lifetimeID
        do {
            let saved = try await dependencies.configuration.snapshot(scope)
            guard !Task.isCancelled, isCurrent(lifetime), registryObservation?.savedID == saved.id,
                  saved.id == observed.savedID, let registry = saved.providerRegistry else { return nil }
            let export: ProviderRegistryJSON
            if let transfer = dependencies.registryTransfer {
                export = try await transfer.ordinaryExport(expected: observed.savedID)
                guard !Task.isCancelled, isCurrent(lifetime), registryObservation?.savedID == observed.savedID else { return nil }
            } else {
                export = try ProviderSettings.ordinaryRegistryExport(registry)
            }
            registryMessage = nil
            return export
        } catch {
            guard !Task.isCancelled, isCurrent(lifetime), registryObservation?.savedID == observed.savedID else { return nil }
            registryMessage = (error as? Failure)?.code == .userRejected
                ? "This registry contains private endpoints and requires a protected transfer."
                : Self.message(for: error)
            return nil
        }
    }

    func reportRegistryFileExportFailure() {
        registryMessage = "The registry file could not be saved."
    }

    func reportRegistryFileImportFailure() {
        registryMessage = "The selected registry file could not be opened."
    }

    func prepareFileReview(_ url: URL) {
        guard canImportRegistry, let transfer = dependencies.registryTransfer, let observation = registryObservation else { return }
        let lifetime = lifetimeID
        registryBusy = true
        Task { @MainActor in
            defer { registryBusy = false }
            do {
                let review = try await transfer.prepareImport(url, expected: observation.savedID)
                guard isCurrent(lifetime), registryObservation?.savedID == observation.savedID else {
                    await transfer.discard(review)
                    return
                }
                fileReview = review
                registryMessage = nil
            } catch {
                if isCurrent(lifetime) { registryMessage = Self.message(for: error) }
            }
        }
    }

    func discardFileReview() {
        guard !registryBusy, uncertainFilePlan == nil,
              let review = fileReview, let transfer = dependencies.registryTransfer else { return }
        fileReview = nil
        registryBusy = true
        Task { @MainActor in
            await transfer.discard(review)
            registryBusy = false
        }
    }

    func saveFileReview() {
        guard canSaveFileReview, let review = fileReview, let transfer = dependencies.registryTransfer else { return }
        let lifetime = lifetimeID
        registryBusy = true
        Task { @MainActor in
            defer { registryBusy = false }
            do {
                let plan: ChangePlan
                if let uncertainFilePlan {
                    plan = uncertainFilePlan
                } else {
                    plan = try await authorize(review.plan, dependencies: dependencies)
                    guard isCurrent(lifetime), registryObservation?.savedID == review.plan.baseSnapshotID else {
                        await transfer.discard(review)
                        fileReview = nil
                        return
                    }
                }
                do {
                    let saved = try await transfer.commit(plan, review: review)
                    uncertainFilePlan = nil
                    fileReview = nil
                    if isCurrent(lifetime) {
                        registryMessage = "Registry saved at revision \(saved.revision.rawValue). Provider activation is separate."
                    }
                } catch let failure as Failure where failure.code == .unknownOutcome || failure.code == .partialEffect {
                    uncertainFilePlan = plan
                    if isCurrent(lifetime) { registryMessage = "The save outcome is uncertain. Check the original save before importing another file." }
                }
            } catch {
                if isCurrent(lifetime) {
                    registryMessage = Self.message(for: error)
                } else if uncertainFilePlan == nil {
                    await transfer.discard(review)
                    fileReview = nil
                }
            }
        }
    }

    func saveRegistry() {
        guard canSaveRegistry, !editorBusy,
              let baseID = registryDraftBaseID,
              let registryScope = try? SettingScope(identity: baseID.scope) else { return }
        let rows: [ProviderRegistryEntry]
        do {
            rows = try materializedRegistryCandidate()
        } catch {
            registryMessage = Self.message(for: error)
            return
        }
        guard let owner = self.registryObservation,
              owner.savedID == baseID else {
            registryDraftStale = true
            registryMessage = "The saved registry changed. Reload or discard this candidate before saving."
            return
        }
        registryBusy = true
        let requestID = UUID()
        registryRefreshID = requestID
        let dependencies = self.dependencies
        let lifetime = lifetimeID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.registryRefreshID == requestID {
                    self.registryBusy = false
                    self.registryRefreshID = nil
                }
            }
            do {
                let current = try await dependencies.configuration.snapshot(registryScope)
                guard current.id == baseID else { throw ProviderSettingsPresentationFailure.stale }
                let context = try await dependencies.contextForSnapshot(registryScope, current.id)
                guard context.scope == registryScope.identity,
                      context.configurationRevision == current.revision,
                      !Task.isCancelled else { throw ProviderSettingsPresentationFailure.stale }
                let candidate = try ProviderRegistrySnapshot(entries: rows)
                let draft = try ConfigDraft(
                    scope: registryScope,
                    baseSnapshotID: current.id,
                    context: context,
                    changes: [],
                    providerRegistry: candidate
                )
                let plan = try await dependencies.configuration.preview(
                    draft, expectedRevision: current.revision.rawValue
                )
                guard !Task.isCancelled, self?.isCurrent(lifetime) == true,
                      self?.registryRefreshID == requestID else { return }
                let authorized = try await self?.authorize(plan, dependencies: dependencies)
                guard let authorized, self?.isCurrent(lifetime) == true,
                      self?.registryRefreshID == requestID else { return }
                let result = try await dependencies.configuration.apply(authorized)
                guard let self, self.registryRefreshID == requestID else { return }
                self.registryBusy = false
                self.registryRefreshID = nil
                self.registryDraftBaseID = result.savedSnapshot.id
                self.registryDraftID = UUID()
                self.registryDraft = rows
                self.invalidateTransitionPreview(message: "The registry was saved; preview the provider transition again.")
                self.registryBaseRows = rows
                self.registryNameEdits = [:]
                self.registryEndpointEdits = [:]
                self.registryHiddenEdits = [:]
                self.registryDraftStale = false
                self.registryMessage = Self.applyDescription(result)
                self.runtimeStatus = nil
                self.transitionPreview = nil
                self.transitionPreviewActionID = nil
                self.transitionState = nil
                if !self.transitionSubmissionInFlight {
                    self.transitionRequestID = UUID()
                    self.transitionMessage = "The saved registry changed; preview the provider transition again."
                }
                // Saved state comes from M02. The M04 observation remains the authority for
                // refresh and runtime state and is updated only when its stream reports it.
            } catch {
                guard let self, self.registryRefreshID == requestID else { return }
                self.registryMessage = Self.message(for: error)
                if error is ProviderSettingsPresentationFailure { self.registryDraftStale = true }
            }
        }
    }

    func providerSelectionAction(for row: ProviderRegistryEntry) -> @MainActor () -> Void {
        let lifetime = lifetimeID
        let observationID = registryObservationID
        let registryID = registryObservation?.savedID
        return { [weak self] in
            guard let self, let observationID, let registryID,
                  self.selectionAuthorityIsCurrent(
                    row, lifetime: lifetime, observationID: observationID, registryID: registryID
                  ) else { return }
            self.requestProviderSelection(
                row, lifetime: lifetime, observationID: observationID, registryID: registryID
            )
        }
    }

    func selectProvider(_ row: ProviderRegistryEntry) {
        guard let observationID = registryObservationID,
              let registryID = registryObservation?.savedID,
              selectionAuthorityIsCurrent(
                row, lifetime: lifetimeID, observationID: observationID, registryID: registryID
              ) else { return }
        requestProviderSelection(
            row, lifetime: lifetimeID, observationID: observationID, registryID: registryID
        )
    }

    private func selectionAuthorityIsCurrent(
        _ row: ProviderRegistryEntry,
        lifetime: UUID,
        observationID: UUID,
        registryID: ConfigSnapshotID
    ) -> Bool {
        isCurrent(lifetime) && registryObservationID == observationID
            && registryObservation?.savedID == registryID
            && savedRows.contains(where: { $0 == row })
    }

    private func requestProviderSelection(
        _ row: ProviderRegistryEntry,
        lifetime: UUID,
        observationID: UUID,
        registryID: ConfigSnapshotID
    ) {
        guard selectionAuthorityIsCurrent(
            row, lifetime: lifetime, observationID: observationID, registryID: registryID
        ), !row.isHidden, !registryBusy, !editorBusy, !transitionBusy else { return }
        guard !editorRecoveryRequired else {
            editorMessage = "The previous save requires reconciliation. Resolve it before changing providers."
            return
        }
        if selectedRowID == row.id, runtimeStatus != nil { return }
        if hasEditorEdits || hasUnvalidatedEditorInput {
            let request = ProviderSettingsPendingProviderSwitch(
                id: UUID(), row: row, registryID: registryID,
                registryObservationID: observationID, presentationID: lifetime
            )
            pendingProviderSwitch = request
            pendingDiscardRowID = row.id
            return
        }
        loadProvider(row, registryID: registryID, observationID: observationID, presentationID: lifetime)
    }

    func providerSwitchDecisionAction(discard: Bool) -> @MainActor () -> Void {
        let requestID = pendingProviderSwitch?.id
        return { [weak self] in
            guard let self, let requestID else { return }
            self.resolveProviderSwitch(requestID: requestID, discard: discard)
        }
    }

    func providerSwitchDismissalAction() -> @MainActor () -> Void {
        let requestID = pendingProviderSwitch?.id
        let presentationID = pendingProviderSwitch?.presentationID
        return { [weak self] in
            guard let self, let requestID,
                  self.pendingProviderSwitch?.presentationID == presentationID else { return }
            self.resolveProviderSwitch(requestID: requestID, discard: false)
        }
    }

    func confirmProviderSwitch(discardCurrentCandidate: Bool) {
        guard let requestID = pendingProviderSwitch?.id else { return }
        resolveProviderSwitch(requestID: requestID, discard: discardCurrentCandidate)
    }

    private func resolveProviderSwitch(requestID: UUID, discard: Bool) {
        guard !editorBusy, !transitionBusy,
              let request = pendingProviderSwitch, request.id == requestID else { return }
        guard selectionAuthorityIsCurrent(
            request.row,
            lifetime: request.presentationID,
            observationID: request.registryObservationID,
            registryID: request.registryID
        ) else {
            pendingProviderSwitch = nil
            pendingDiscardRowID = nil
            registryMessage = "The saved provider changed while the discard decision was open. Review the current registry again."
            return
        }
        pendingProviderSwitch = nil
        pendingDiscardRowID = nil
        guard discard else { return }
        guard !editorRecoveryRequired else {
            editorMessage = "The previous save requires reconciliation. The current candidate was retained."
            return
        }
        loadProvider(
            request.row,
            registryID: request.registryID,
            observationID: request.registryObservationID,
            presentationID: request.presentationID
        )
    }

    private func loadProvider(
        _ row: ProviderRegistryEntry,
        registryID: ConfigSnapshotID,
        observationID: UUID,
        presentationID: UUID
    ) {
        guard selectionAuthorityIsCurrent(
            row, lifetime: presentationID, observationID: observationID, registryID: registryID
        ), !editorRecoveryRequired, let scope = dependencies.providerScope,
              let preparation = dependencies.preparation else { return }
        let selectionID = UUID()
        selectionRequestID = selectionID
        configurationObservationID = UUID()
        configurationObservationTask?.cancel()
        configurationObservationTask = nil
        transitionRequestID = UUID()
        transitionPreviewActionID = nil
        selectedRowID = row.id
        runtimeStatus = nil
        runtimeMessage = "Checking current owner-reported availability."
        transitionPreview = nil
        transitionPreviewActionID = nil
        transitionState = nil
        transitionMessage = nil
        editorSession = nil
        editorBaseSnapshotID = nil
        editorPresentationID = UUID()
        editorCandidateID = UUID()
        editorState = nil
        editorFields = []
        rawJSONBuffer = ""
        rawJSONNeedsValidation = false
        pendingInteractiveValues = [:]
        pendingResetFields = []
        editorInputID = UUID()
        editorStale = false
        editorCurrentRevision = nil
        editorObservationUnavailable = false
        editorMessage = nil
        editorOperationID = nil
        editorBusy = false
        let dependencies = self.dependencies
        let lifetime = presentationID
        Task { @MainActor [weak self] in
            let selection = AnisetteSelection.remote(rowID: row.id, providerID: row.bridgedProviderID)
            do {
                let status = try await preparation.providerStatus(
                    for: scope,
                    selection: selection
                )
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID,
                      self.savedRows.contains(where: { $0 == row }) else { return }
                let expectedRegistryID = registryID
                self.runtimeStatus = status
                if let status {
                    guard status.scope == scope,
                          status.selection == selection,
                          status.registryID == expectedRegistryID,
                          status.endpointDigest == row.endpoint.digest else {
                        self.runtimeStatus = nil
                        self.runtimeMessage = "The owner status does not match the current installation, provider, or saved registry revision."
                        return
                    }
                    self.runtimeMessage = "Availability is an owner observation, separate from the saved server list."
                } else {
                    self.runtimeMessage = "The owner has no current status for this provider."
                }
            } catch {
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID else { return }
                self.runtimeMessage = Self.message(for: error)
            }

            do {
                let storageScope = try scope.protectedStorageScope()
                let settingScope = try SettingScope(identity: storageScope, providerID: row.bridgedProviderID)
                let snapshot = try await dependencies.configuration.snapshot(settingScope)
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID,
                      self.savedRows.contains(where: { $0 == row }) else { return }
                let context = try await dependencies.contextForSnapshot(settingScope, snapshot.id)
                guard context.scope == settingScope.identity,
                      context.configurationRevision == snapshot.revision,
                      self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID,
                      self.savedRows.contains(where: { $0 == row }) else {
                    throw ProviderSettingsPresentationFailure.stale
                }
                let session = try await ConfigurationEditorSession.open(
                    editor: .anisette,
                    configuration: dependencies.configuration,
                    scope: settingScope,
                    context: context
                )
                guard self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID,
                      self.savedRows.contains(where: { $0 == row }) else { return }
                self.editorSession = session
                let openedState = await session.state()
                guard self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID,
                      self.savedRows.contains(where: { $0 == row }) else { return }
                self.editorBaseSnapshotID = openedState.baseSnapshotID
                self.editorState = openedState
                self.editorFields = Self.fields(from: openedState)
                self.rawJSONBuffer = self.editorState?.rawJSONText ?? ""
                self.rawJSONNeedsValidation = false
                self.pendingInteractiveValues = [:]
                self.pendingResetFields = []
                self.editorMessage = "Interactive and Raw JSON views share this revision-bound candidate."
                self.observeConfiguration(settingScope, session: openedState.baseSnapshotID,
                                          lifetimeID: lifetime, selectionID: selectionID,
                                          presentationID: lifetime, registryObservationID: observationID,
                                          registryID: registryID)
            } catch {
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.registryObservationID == observationID,
                      self.registryObservation?.savedID == registryID else { return }
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    private func observeConfiguration(
        _ scope: SettingScope,
        session baseID: ConfigSnapshotID,
        lifetimeID expectedLifetime: UUID,
        selectionID: UUID,
        presentationID: UUID,
        registryObservationID expectedRegistryObservationID: UUID,
        registryID: ConfigSnapshotID
    ) {
        configurationObservationTask?.cancel()
        let observationID = UUID()
        configurationObservationID = observationID
        let configuration = dependencies.configuration
        configurationObservationTask = Task { @MainActor [weak self] in
            do {
                let stream = try await configuration.observeSnapshots(scope)
                guard !Task.isCancelled, let self,
                      self.isCurrent(expectedLifetime), self.lifetimeID == presentationID,
                      self.selectionRequestID == selectionID,
                      self.configurationObservationID == observationID,
                      self.registryObservationID == expectedRegistryObservationID,
                      self.registryObservation?.savedID == registryID else { return }
                for try await snapshot in stream {
                    guard !Task.isCancelled,
                          self.isCurrent(expectedLifetime), self.lifetimeID == presentationID,
                          self.selectionRequestID == selectionID,
                          self.configurationObservationID == observationID,
                          self.registryObservationID == expectedRegistryObservationID,
                          self.registryObservation?.savedID == registryID else { return }
                    guard snapshot.scope == scope,
                          snapshot.schemaVersion == SettingSchema.v1Version,
                          snapshot.id.scope == scope.identity else {
                        self.editorStale = true
                        self.editorMessage = "Configuration observation failed identity validation. Reload before saving."
                        return
                    }
                    if snapshot.revision.rawValue > baseID.revision.rawValue {
                        let revisionAlreadyPresented = self.editorCurrentRevision == snapshot.revision
                        if let preview = self.transitionPreview,
                           preview.intent.settingsID != snapshot.id {
                            self.transitionPreview = nil
                            self.transitionPreviewActionID = nil
                            self.transitionMessage = "The M02 configuration changed; preview the provider transition again."
                        }
                        self.editorStale = true
                        self.editorCurrentRevision = snapshot.revision
                        // The save result publishes its own revision before or after this stream
                        // event. A delayed observation of that same revision must not replace the
                        // more precise committed or reconciliation result.
                        if !revisionAlreadyPresented {
                            self.editorMessage = "A newer M02 revision is saved. The local candidate is preserved but cannot be submitted."
                        }
                    } else if snapshot.id != baseID {
                        self.editorStale = true
                        self.editorMessage = "The observed M02 snapshot does not match the editor revision. Reload before saving."
                    }
                }
                guard self.isCurrent(expectedLifetime), self.lifetimeID == presentationID,
                      self.selectionRequestID == selectionID,
                      self.configurationObservationID == observationID,
                      self.registryObservationID == expectedRegistryObservationID,
                      self.registryObservation?.savedID == registryID else { return }
                self.editorObservationUnavailable = true
                self.editorMessage = "M02 observation ended. The candidate is retained, but saving is unavailable until re-observed."
            } catch {
                guard let self, self.isCurrent(expectedLifetime), self.lifetimeID == presentationID,
                      self.selectionRequestID == selectionID,
                      self.configurationObservationID == observationID,
                      self.registryObservationID == expectedRegistryObservationID,
                      self.registryObservation?.savedID == registryID else { return }
                self.editorObservationUnavailable = true
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    func editorActions(for state: ConfigurationEditorSessionState) -> ProviderSettingsEditorActions {
        let isCurrentState = editorState.map {
            $0.scope == state.scope && $0.baseSnapshotID == state.baseSnapshotID
                && $0.candidate == state.candidate && $0.viewMode == state.viewMode
        } == true
        let context = ProviderSettingsEditorCallbackContext(
            lifetimeID: lifetimeID,
            selectionID: isCurrentState ? selectionRequestID : nil,
            editorPresentationID: isCurrentState ? editorPresentationID : nil,
            candidateID: isCurrentState ? editorCandidateID : nil,
            scope: state.scope,
            baseSnapshotID: state.baseSnapshotID,
            viewMode: state.viewMode
        )
        let inputID = editorInputID
        let fieldDefaults = Dictionary(
            uniqueKeysWithValues: Self.fields(from: state).map { ($0.settingID, $0.value ?? "") }
        )
        return ProviderSettingsEditorActions(
            viewMode: { [weak self] in
                guard let self, self.editorCallbackIsCurrent(context) else { return state.viewMode }
                return self.editorState?.viewMode ?? state.viewMode
            },
            setViewMode: { [weak self] mode in
                guard let self, self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.setEditorMode(mode)
            },
            interactiveValue: { [weak self] settingID in
                guard let self, context.viewMode == .interactive,
                      self.editorCallbackIsCurrent(context) else { return fieldDefaults[settingID] ?? "" }
                return self.pendingInteractiveValues[settingID]
                    ?? self.editorFields.first(where: { $0.settingID == settingID })?.value
                    ?? fieldDefaults[settingID]
                    ?? ""
            },
            setInteractiveValue: { [weak self] value, settingID in
                guard let self, context.viewMode == .interactive,
                      self.editorCallbackIsCurrent(context) else { return }
                self.stageInteractiveValue(value, settingID: settingID)
            },
            resetInteractiveValue: { [weak self] settingID in
                guard let self, context.viewMode == .interactive,
                      self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.stageInteractiveReset(settingID: settingID)
            },
            applyInteractiveEdits: { [weak self] in
                guard let self, context.viewMode == .interactive,
                      self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.applyInteractiveEdits()
            },
            rawJSONText: { [weak self] in
                guard let self, context.viewMode == .rawJSON,
                      self.editorCallbackIsCurrent(context) else { return state.rawJSONText ?? "" }
                return self.rawJSONBuffer
            },
            setRawJSONText: { [weak self] value in
                guard let self, context.viewMode == .rawJSON,
                      self.editorCallbackIsCurrent(context) else { return }
                self.editRawJSON(value)
            },
            decodeRawJSON: { [weak self] in
                guard let self, context.viewMode == .rawJSON,
                      self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.decodeRawJSON()
            },
            importRawJSON: { [weak self] in
                guard let self, context.viewMode == .rawJSON,
                      self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.importRawJSON()
            },
            save: { [weak self] in
                guard let self, self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.saveEditor()
            },
            reload: { [weak self] in
                guard let self, self.editorReloadCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.reloadEditor(discardCandidate: true)
            },
            previewProviderChange: { [weak self] in
                guard let self, self.editorCallbackIsCurrent(context, expectedInputID: inputID) else { return }
                self.previewProviderChange()
            }
        )
    }

    func setEditorMode(_ mode: ConfigurationEditorViewMode) {
        guard let session = editorSession, !editorInputDisabled else { return }
        guard let currentMode = editorState?.viewMode else { return }
        if currentMode == mode { return }
        editorBusy = true
        let operationID = UUID()
        editorOperationID = operationID
        let lifetime = lifetimeID
        let selectionID = selectionRequestID
        let inputID = editorInputID
        let pendingChanges = currentMode == .interactive ? pendingInteractiveChanges() : []
        let rawText = rawJSONBuffer
        let rawNeedsValidation = rawJSONNeedsValidation
        Task { @MainActor [weak self] in
            defer {
                if let self, self.editorOperationID == operationID {
                    self.editorOperationID = nil
                    self.editorBusy = false
                }
            }
            do {
                if !pendingChanges.isEmpty {
                    let accepted = try await session.updateInteractive(pendingChanges)
                    guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                          self.editorInputID == inputID else { return }
                    self.acceptEditorState(accepted)
                    self.pendingInteractiveValues = [:]
                    self.pendingResetFields = []
                }
                if currentMode == .rawJSON, rawNeedsValidation, mode == .interactive {
                    _ = try await session.editRawJSON(rawText)
                }
                let state = try await session.selectViewMode(rawValue: mode.rawValue)
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                guard self.editorInputID == inputID else {
                    self.editorMessage = "A newer editor input is waiting for validation. The accepted candidate was retained."
                    return
                }
                self.acceptEditorState(state)
                self.rawJSONBuffer = state.rawJSONText ?? ""
                self.rawJSONNeedsValidation = false
                if mode == .interactive {
                    self.pendingInteractiveValues = [:]
                    self.pendingResetFields = []
                }
                self.editorMessage = state.viewMode == .rawJSON
                    ? "Raw JSON is a transient view of the same candidate."
                    : "Interactive view is editing the same candidate."
            } catch {
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    func stageInteractiveValue(_ value: String, settingID: String) {
        guard !editorBusy, !editorStale, editorState?.viewMode == .interactive,
              Self.fieldContracts.contains(where: { $0.settingID == settingID }) else { return }
        pendingInteractiveValues[settingID] = value
        pendingResetFields.remove(settingID)
        invalidateTransitionPreview(message: "The configuration candidate changed; preview the provider transition again.")
        editorInputID = UUID()
    }

    func stageInteractiveReset(settingID: String) {
        guard !editorBusy, !editorStale, editorState?.viewMode == .interactive,
              Self.fieldContracts.contains(where: { $0.settingID == settingID }) else { return }
        pendingInteractiveValues.removeValue(forKey: settingID)
        pendingResetFields.insert(settingID)
        invalidateTransitionPreview(message: "The configuration candidate changed; preview the provider transition again.")
        editorInputID = UUID()
    }

    func applyInteractiveEdits() {
        guard let session = editorSession, let before = editorState,
              before.viewMode == .interactive, !editorBusy, !editorStale else { return }
        let changes = pendingInteractiveChanges()
        guard !changes.isEmpty else {
            pendingInteractiveValues = [:]
            pendingResetFields = []
            return
        }
        editorBusy = true
        let operationID = UUID()
        editorOperationID = operationID
        let lifetime = lifetimeID
        let selectionID = selectionRequestID
        let inputID = editorInputID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.editorOperationID == operationID {
                    self.editorOperationID = nil
                    self.editorBusy = false
                }
            }
            do {
                let latest = try await session.updateInteractive(changes)
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                self.acceptEditorState(latest)
                if self.editorInputID == inputID {
                    self.pendingInteractiveValues = [:]
                    self.pendingResetFields = []
                    self.editorMessage = "The complete candidate passed one M02 preview. Nothing has been saved yet."
                } else {
                    self.editorMessage = "A newer interactive edit remains staged and must be validated before saving."
                }
            } catch {
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                let current = await session.state()
                self.acceptEditorState(current)
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    func editRawJSON(_ text: String) {
        guard editorSession != nil, editorState?.viewMode == .rawJSON, !editorBusy else { return }
        rawJSONBuffer = text
        rawJSONNeedsValidation = true
        invalidateTransitionPreview(message: "The configuration candidate changed; preview the provider transition again.")
        editorInputID = UUID()
    }

    func decodeRawJSON() { runRawEditorOperation(import: false) }
    func importRawJSON() { runRawEditorOperation(import: true) }

    private func runRawEditorOperation(import shouldImport: Bool) {
        guard let session = editorSession, let state = editorState,
              state.viewMode == .rawJSON, !editorBusy else { return }
        let text = rawJSONBuffer
        editorBusy = true
        let operationID = UUID()
        editorOperationID = operationID
        let lifetime = lifetimeID
        let selectionID = selectionRequestID
        let inputID = editorInputID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.editorOperationID == operationID {
                    self.editorOperationID = nil
                    self.editorBusy = false
                }
            }
            do {
                let next: ConfigurationEditorSessionState
                if shouldImport {
                    next = try await session.importRawJSON(Data(text.utf8))
                } else {
                    _ = try await session.editRawJSON(text)
                    next = try await session.decodeRawJSON()
                }
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                guard self.editorInputID == inputID else {
                    self.editorMessage = "A newer Raw JSON edit remains unvalidated. The accepted candidate was retained."
                    return
                }
                self.acceptEditorState(next)
                self.rawJSONBuffer = next.rawJSONText ?? text
                self.rawJSONNeedsValidation = false
                self.editorMessage = "The full JSON candidate passed M02 validation. Active configuration is unchanged until saved."
            } catch {
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID else { return }
                let current = await session.state()
                self.acceptEditorState(current)
                self.rawJSONBuffer = text
                self.rawJSONNeedsValidation = true
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    func saveEditor() {
        guard canSaveEditor, !editorObservationUnavailable,
              let session = editorSession,
              let state = editorState else { return }
        editorBusy = true
        let operationID = UUID()
        editorOperationID = operationID
        let lifetime = lifetimeID
        let selectionID = selectionRequestID
        let dependencies = self.dependencies
        Task { @MainActor [weak self] in
            defer {
                if let self, self.editorOperationID == operationID {
                    self.editorOperationID = nil
                    self.editorBusy = false
                }
            }
            do {
                let authorized = try await self?.authorize(state.changePlan, dependencies: dependencies)
                guard let self, self.isCurrent(lifetime), self.selectionRequestID == selectionID,
                      self.editorOperationID == operationID, let authorized else { return }
                let result = try await session.save(authorizedPlan: authorized)
                guard self.editorOperationID == operationID,
                      self.editorBaseSnapshotID == state.baseSnapshotID else { return }
                let savedState = await session.state()
                self.acceptEditorState(savedState)
                self.editorRecoveryRequired = savedState.requiresReconciliation
                self.editorMessage = Self.applyDescription(result)
                self.editorStale = true
                self.editorCurrentRevision = result.savedSnapshot.revision
                if !savedState.requiresReconciliation {
                    self.editorMessage = Self.applyDescription(result)
                        + " Reload the saved revision before editing or previewing a provider change."
                }
            } catch {
                guard let self, self.editorOperationID == operationID,
                      self.editorBaseSnapshotID == state.baseSnapshotID else { return }
                let latest = await session.state()
                self.acceptEditorState(latest)
                self.editorRecoveryRequired = latest.requiresReconciliation
                self.editorStale = latest.isClosed
                self.editorMessage = Self.message(for: error)
            }
        }
    }

    func reloadEditor(discardCandidate: Bool) {
        guard discardCandidate, !editorRecoveryRequired, !editorBusy, !transitionBusy,
              let row = savedRows.first(where: { $0.id == selectedRowID }),
              let observationID = registryObservationID,
              let registryID = registryObservation?.savedID else { return }
        loadProvider(row, registryID: registryID, observationID: observationID, presentationID: lifetimeID)
    }

    func previewProviderChange() {
        guard !transitionBusy,
              let row = savedRows.first(where: { $0.id == selectedRowID }),
              !row.isHidden,
              let registryID = registryObservation?.savedID,
              let settingsID = editorBaseSnapshotID,
              !hasRegistryEdits,
              !hasEditorEdits,
              !hasUnvalidatedEditorInput,
              !editorStale,
              !editorRecoveryRequired,
              !editorObservationUnavailable,
              editorState?.isClosed == false,
              let scope = dependencies.providerScope, case .account = scope.owner,
              let preparation = dependencies.preparation else {
            transitionMessage = "Save or reload the candidate and select an available saved provider before preview."
            return
        }
        transitionBusy = true
        let requestID = UUID()
        transitionRequestID = requestID
        transitionPreview = nil
        transitionPreviewActionID = nil
        transitionState = nil
        let selection = AnisetteSelection.remote(rowID: row.id, providerID: row.bridgedProviderID)
        let dependencies = self.dependencies
        let lifetime = lifetimeID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.transitionRequestID == requestID {
                    self.transitionBusy = false
                }
            }
            do {
                let status = try await preparation.providerStatus(
                    for: scope, selection: selection
                )
                guard let self, self.isCurrent(lifetime), self.transitionRequestID == requestID else { return }
                guard let status,
                      status.scope == scope,
                      status.selection == selection,
                      status.registryID == registryID,
                      status.endpointDigest == row.endpoint.digest,
                      self.registryObservation?.savedID == registryID,
                      self.editorBaseSnapshotID == settingsID,
                      self.selectedRowID == row.id else {
                    self.transitionMessage = "The M04 owner has no exact current status for this provider."
                    self.transitionBusy = false
                    return
                }
                self.runtimeStatus = status
                let operation = OperationIdentity(
                    operationID: OperationID(rawValue: UUID()),
                    attemptID: AttemptID(rawValue: UUID())
                )
                let deadline = try MonotonicDeadline.after(
                    nanoseconds: 120_000_000_000, using: dependencies.clock
                )
                let intent = try ProviderTransitionIntent(
                    operation: operation,
                    scope: scope,
                    selection: selection,
                    settingsID: settingsID,
                    registryID: registryID,
                    generations: status.generations,
                    deadline: deadline
                )
                let preview = try await preparation.previewTransition(intent)
                guard self.isCurrent(lifetime), self.transitionRequestID == requestID,
                      self.registryObservation?.savedID == registryID,
                      self.editorBaseSnapshotID == settingsID,
                      self.selectedRowID == row.id,
                      preview.intent == intent,
                      preview.status.scope == scope,
                      preview.status.selection == selection,
                      preview.status.registryID == registryID,
                      preview.status.endpointDigest == row.endpoint.digest,
                      !self.hasRegistryEdits,
                      !self.editorStale,
                      !self.editorRecoveryRequired,
                      !self.editorObservationUnavailable,
                      preview.disclosure != nil else {
                    self.transitionMessage = "M04 returned a preview that is not bound to the exact saved provider and disclosure."
                    return
                }
                self.transitionPreview = preview
                self.transitionPreviewActionID = requestID
                self.transitionMessage = preview.status.requiresDrain
                    ? "M04 requires draining current provider work before this change can activate."
                    : "M04 reports that this transition does not require a drain."
            } catch {
                guard let self, self.isCurrent(lifetime), self.transitionRequestID == requestID else { return }
                self.transitionMessage = Self.message(for: error)
            }
        }
    }

    func transitionConfirmationAction(for preview: ProviderTransitionPreview) -> @MainActor () -> Void {
        let actionID = transitionPreviewActionID
        return { [weak self] in
            guard let self, let actionID,
                  self.transitionPreviewActionID == actionID,
                  self.transitionPreview == preview,
                  self.transitionPreviewIsCurrent(preview) else { return }
            self.submitProviderChange(preview, actionID: actionID)
        }
    }

    func submitProviderChange() {
        guard let preview = transitionPreview, let actionID = transitionPreviewActionID else {
            transitionMessage = "The M04 preview is no longer current or eligible. Preview the transition again."
            return
        }
        submitProviderChange(preview, actionID: actionID)
    }

    private func submitProviderChange(_ preview: ProviderTransitionPreview, actionID: UUID) {
        guard !transitionBusy, transitionPreviewActionID == actionID,
              transitionPreview == preview, let owner = dependencies.preparation,
              transitionPreviewIsCurrent(preview) else {
            transitionMessage = "The M04 preview is no longer current or eligible. Preview the transition again."
            transitionPreview = nil
            transitionPreviewActionID = nil
            return
        }
        transitionPreviewActionID = nil
        transitionBusy = true
        transitionSubmissionInFlight = true
        transitionState = .prepared(preview)
        transitionMessage = "M04 owns consent, draining, activation and reconciliation."
        let requestID = UUID()
        transitionRequestID = requestID
        Task { @MainActor [weak self] in
            defer {
                if let self, self.transitionRequestID == requestID {
                    self.transitionBusy = false
                    self.transitionSubmissionInFlight = false
                }
            }
            do {
                let state = try await owner.submitTransition(preview, interaction: .foreground)
                guard let self, self.transitionRequestID == requestID else { return }
                self.transitionState = state
                self.transitionMessage = Self.transitionDescription(state)
            } catch {
                guard let self, self.transitionRequestID == requestID else { return }
                self.transitionMessage = Self.message(for: error)
                if let failure = error as? Failure,
                   failure.code == .unknownOutcome || failure.code == .partialEffect {
                    let state = await owner.transitionState(id: preview.id)
                    guard self.transitionRequestID == requestID else { return }
                    self.transitionState = state
                }
            }
        }
    }

    private func transitionPreviewIsCurrent(_ preview: ProviderTransitionPreview) -> Bool {
        guard case let .remote(rowID, providerID) = preview.intent.selection,
              let observation = registryObservation,
              let row = savedRows.first(where: { $0.id == rowID }),
              let disclosure = preview.disclosure else { return false }
        return preview.status.isEligible
            && preview.intent.scope == dependencies.providerScope
            && preview.intent.registryID == observation.savedID
            && preview.intent.settingsID == editorBaseSnapshotID
            && providerID == row.bridgedProviderID
            && preview.status.scope == dependencies.providerScope
            && preview.status.selection == preview.intent.selection
            && preview.status.registryID == observation.savedID
            && preview.status.endpointDigest == row.endpoint.digest
            && preview.status.generations == preview.intent.generations
            && disclosure.intent == preview.intent
            && disclosure.endpointDigest == row.endpoint.digest
            && !row.isHidden
            && !hasRegistryEdits
            && !hasEditorEdits
            && !hasUnvalidatedEditorInput
            && !editorStale
            && !editorRecoveryRequired
            && !editorObservationUnavailable
    }

    private func authorize(
        _ plan: ChangePlan,
        dependencies: ProviderSettingsPresentationDependencies
    ) async throws -> ChangePlan {
        guard plan.requiresExplicitAuthorization else { return plan }
        let now = Date()
        let expiresAt = min(now.addingTimeInterval(45), plan.validation.context.deadline.instant)
        guard expiresAt > now else { throw ProviderSettingsPresentationFailure.stale }
        let attemptID = AttemptID(rawValue: UUID())
        let deadline = try MonotonicDeadline.after(nanoseconds: 45_000_000_000, using: dependencies.clock)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: UUID()),
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: plan.validation.context.generations,
            deadline: deadline,
            choices: [.approve, .reject]
        )
        let answer = try await dependencies.decisions.request(request, interaction: .foreground)
        guard !Task.isCancelled else { throw ProviderSettingsPresentationFailure.cancelled }
        let validationContext = DecisionValidationContext(
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations
        )
        guard try request.validate(answer, in: validationContext, at: dependencies.clock.now()) == .approve else {
            throw ProviderSettingsPresentationFailure.rejected
        }
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: validationContext,
            at: dependencies.clock.now(),
            expiresAt: expiresAt
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private func receive(
        _ value: ProviderRegistryObservation,
        lifetimeID expected: UUID,
        registrationID: UUID
    ) {
        guard isCurrent(expected), registryObservationID == registrationID,
              value.savedID.scope == (try? Scope(installationID: dependencies.registryInstallation)),
              value.savedID.schemaVersion == SettingSchema.v1Version else {
            registryUnavailable = true
            registryMessage = "The M04 registry observation did not match this installation and schema."
            return
        }
        if let current = registryObservation {
            if value.savedID.revision.rawValue < current.savedID.revision.rawValue {
                registryMessage = "Ignored a stale registry observation; the newer saved revision remains displayed."
                return
            }
            if value.savedID.revision == current.savedID.revision {
                guard value.savedID == current.savedID, value.savedRows == current.savedRows else {
                    registryUnavailable = true
                    registryMessage = "Conflicting registry data was reported for one M02 revision."
                    return
                }
                registryObservation = value
                if !hasRegistryEdits { registryMessage = Self.refreshDescription(value.refresh) }
                return
            }
            if value.savedID != current.savedID {
                runtimeStatus = nil
                runtimeMessage = "The saved registry revision changed. Select the provider again to refresh owner availability."
                transitionPreview = nil
                transitionPreviewActionID = nil
                transitionState = nil
                if !transitionSubmissionInFlight {
                    transitionRequestID = UUID()
                    transitionBusy = false
                    transitionMessage = "The saved registry changed; preview the provider transition again."
                }
            }
        }

        if hasRegistryEdits {
            registryDraftStale = true
            registryMessage = "The saved registry changed while a local candidate was open. The candidate is preserved."
        } else {
            registryBaseRows = value.savedRows.entries
            registryDraft = value.savedRows.entries
            registryDraftID = UUID()
            registryDraftBaseID = value.savedID
            registryDraftStale = false
        }
        registryObservation = value
        registryUnavailable = false
        if !hasRegistryEdits { registryMessage = Self.refreshDescription(value.refresh) }
    }

    private func registryStreamEnded(lifetimeID expected: UUID, registrationID: UUID) {
        guard isCurrent(expected), registryObservationID == registrationID else { return }
        registryUnavailable = true
        registryMessage = "The M04 registry observation ended. Reopen this screen to attach a fresh observation."
    }

    private func acceptEditorState(_ state: ConfigurationEditorSessionState) {
        let previousState = editorState
        if previousState?.candidate != state.candidate {
            invalidateTransitionPreview(message: "The configuration candidate changed; preview the provider transition again.")
        }
        if previousState == nil || previousState?.candidate != state.candidate
            || previousState?.baseSnapshotID != state.baseSnapshotID
            || previousState?.scope != state.scope
            || previousState?.viewMode != state.viewMode
            || previousState?.isClosed != state.isClosed {
            editorCandidateID = UUID()
        }
        editorState = state
        editorFields = Self.fields(from: state)
        if state.viewMode != .rawJSON {
            rawJSONBuffer = ""
            rawJSONNeedsValidation = false
        } else if !rawJSONNeedsValidation {
            rawJSONBuffer = state.rawJSONText ?? ""
        }
    }

    private func materializedRegistryCandidate() throws -> [ProviderRegistryEntry] {
        let rows = try registryDraft.map { row in
            try ProviderRegistryEntry(
                id: row.id,
                name: registryNameEdits[row.id] ?? row.name,
                endpoint: ProviderRegistryEndpoint(registryEndpointEdits[row.id] ?? row.endpoint.canonicalASCII),
                isHidden: registryHiddenEdits[row.id] ?? row.isHidden
            )
        }
        _ = try ProviderRegistrySnapshot(entries: rows)
        return rows
    }

    private func pendingInteractiveChanges() -> [ConfigurationEditorFieldChange] {
        Self.fieldContracts.compactMap { contract in
            if pendingResetFields.contains(contract.settingID) {
                return ConfigurationEditorFieldChange(field: contract.field, value: nil)
            }
            guard let value = pendingInteractiveValues[contract.settingID] else { return nil }
            return ConfigurationEditorFieldChange(field: contract.field, value: value)
        }
    }

    private func invalidateTransitionPreview(message: String) {
        guard !transitionSubmissionInFlight else { return }
        let hadPreviewOrRequest = transitionPreview != nil || transitionBusy
        transitionRequestID = UUID()
        transitionPreview = nil
        transitionPreviewActionID = nil
        transitionBusy = false
        if hadPreviewOrRequest { transitionMessage = message }
    }

    private func editorCallbackIdentityIsCurrent(
        _ context: ProviderSettingsEditorCallbackContext,
        expectedInputID: UUID? = nil
    ) -> Bool {
        guard let selectionID = context.selectionID,
              let editorPresentationID = context.editorPresentationID,
              let candidateID = context.candidateID,
              isCurrent(context.lifetimeID),
              selectionRequestID == selectionID,
              self.editorPresentationID == editorPresentationID,
              editorCandidateID == candidateID,
              editorBaseSnapshotID == context.baseSnapshotID,
              let state = editorState,
              state.scope == context.scope,
              state.baseSnapshotID == context.baseSnapshotID,
              state.viewMode == context.viewMode,
              editorSession != nil else { return false }
        if let expectedInputID, editorInputID != expectedInputID { return false }
        return true
    }

    private func editorCallbackIsCurrent(
        _ context: ProviderSettingsEditorCallbackContext,
        expectedInputID: UUID? = nil
    ) -> Bool {
        editorCallbackIdentityIsCurrent(context, expectedInputID: expectedInputID)
            && editorState?.isClosed == false
            && !editorStale
    }

    private func editorReloadCallbackIsCurrent(
        _ context: ProviderSettingsEditorCallbackContext,
        expectedInputID: UUID? = nil
    ) -> Bool {
        editorCallbackIdentityIsCurrent(context, expectedInputID: expectedInputID)
            && !editorRecoveryRequired
            && !editorBusy
            && !transitionBusy
    }

    private func isCurrent(_ expected: UUID) -> Bool {
        lifetimeID == expected
    }

    private static let fieldContracts: [(field: ConfigurationEditorField, settingID: String, title: String)] = [
        (.anisetteClientInfo, "SET-012", "Client information"),
        (.anisetteUserAgent, "SET-013", "User agent"),
        (.anisetteCustomDeviceID, "SET-014", "Custom device ID"),
        (.anisetteCustomLocalUserID, "SET-015", "Custom local user ID"),
        (.anisetteCustomLocale, "SET-016", "Locale"),
        (.anisetteCustomTimeZone, "SET-017", "Time zone"),
        (.anisetteCustomXcodeVersion, "SET-018", "Xcode version"),
        (.anisetteCustomSerialNumber, "SET-019", "Serial number"),
        (.anisetteCustomRoutingInfo, "SET-020", "Routing information")
    ]

    private static func fields(from state: ConfigurationEditorSessionState?) -> [ProviderSettingsFieldPresentation] {
        guard let state else { return [] }
        return fieldContracts.map { contract in
            let entry = state.candidate.entries.first { $0.identifier == contract.settingID }
            let value: String?
            if case let .some(.set(.string(stringValue))) = entry?.action {
                value = stringValue
            } else {
                value = nil
            }
            return ProviderSettingsFieldPresentation(
                field: contract.field,
                settingID: contract.settingID,
                title: contract.title,
                value: value
            )
        }
    }

    private static func refreshDescription(_ state: ProviderListRefreshState) -> String {
        switch state {
        case .idle: "No server-list refresh has been requested."
        case .offline: "Server-list retrieval is offline. The saved registry is still available."
        case .refreshing: "Server-list retrieval is in progress."
        case .refreshed: "The list was retrieved. Review the separate candidate before saving."
        case .unavailable: "Server-list retrieval is unavailable. The saved registry is still available."
        case .failed(let failure): message(for: failure)
        }
    }

    private static func applyDescription(_ result: ConfigurationPlanApplyResult) -> String {
        switch result.status {
        case .saved: "Saved revision \(result.savedSnapshot.revision.rawValue). No active effect was required."
        case .effectsPending: "Saved revision \(result.savedSnapshot.revision.rawValue); owner activation is still pending."
        case .active: "Saved revision \(result.savedSnapshot.revision.rawValue) and owner activation was confirmed."
        case .partiallyApplied: "Saved revision \(result.savedSnapshot.revision.rawValue); partial owner outcome requires recovery."
        case .unknown: "The saved revision is \(result.savedSnapshot.revision.rawValue); the owner outcome is unknown and requires reconciliation."
        }
    }

    private static func transitionDescription(_ state: ProviderTransitionState) -> String {
        switch state {
        case .prepared(let preview):
            preview.status.requiresDrain ? "Prepared; M04 requires a drain before activation." : "Prepared; M04 reports no drain is required."
        case .awaitingConsent: "M04 is awaiting owner-originated consent."
        case .draining: "M04 is draining the exact previous provider generation."
        case .drained: "M04 confirmed the drain; activation remains owner-controlled."
        case .committing: "M04 is committing and verifying the exact activation."
        case .committed: "M04 confirmed provider activation."
        case .cancelled: "M04 cancelled the transition; the current provider state remains owner-controlled."
        case .unavailable: "M04 reports the transition unavailable; no activation was authorized."
        case .failed: "M04 reported a transition failure."
        case .drainFailed: "M04 drain failed; provider resources remain protected."
        case .recoveryRequired: "M04 requires recovery before another transition."
        case .cleanupRecoveryRequired: "M04 retained a cleanup recovery requirement."
        }
    }

    private static func message(for error: any Error) -> String {
        if let failure = error as? Failure {
            return switch failure.code {
            case .cancelled: "The operation was cancelled. No unverified result was accepted."
            case .deadlineExceeded: "The operation expired. No unverified result was accepted."
            case .staleGeneration: "The source revision changed. Reload before continuing."
            case .userRejected: "The requested change was not authorized."
            case .unknownOutcome, .partialEffect: "The result is uncertain. Use the owning recovery workflow before retrying."
            case .unavailable: "The owning service is unavailable. No fallback authority was used."
            default: "The operation failed validation. Existing saved state was preserved."
            }
        }
        if error is ProviderSettingsPresentationFailure { return (error as? ProviderSettingsPresentationFailure)?.message ?? "The request could not be completed." }
        if error is CancellationError { return "The operation was cancelled. Existing saved state was preserved." }
        return "The operation could not be completed. Existing saved state was preserved."
    }
}

private enum ProviderSettingsPresentationFailure: Error {
    case stale
    case cancelled
    case rejected

    var message: String {
        switch self {
        case .stale: "The source revision changed. Reload before continuing."
        case .cancelled: "The operation was cancelled. Existing saved state was preserved."
        case .rejected: "The requested change was not approved."
        }
    }
}

