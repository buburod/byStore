import ByStoreDomain
import Combine
import Foundation

struct DiagnosticsSelection: Equatable, Sendable, CustomDebugStringConvertible {
    let scope: Scope
    let generations: ContextGenerations
    let configurationRevision: ConfigurationRevision
    let diagnosticRevision: DiagnosticRevision

    var debugDescription: String { "DiagnosticsSelection(<redacted>)" }
}

struct DiagnosticsRead: Hashable, Sendable, CustomDebugStringConvertible {
    let operation: OperationIdentity
    let context: FrozenContext
    let deadline: MonotonicDeadline

    var debugDescription: String { "DiagnosticsRead(<redacted>)" }
}

struct DiagnosticsLogSnapshot: Sendable, CustomDebugStringConvertible {
    let read: DiagnosticsRead
    let source: ConsoleLogSource
    let revision: DiagnosticRevision
    let byteCount: UInt64
    let events: [SanitizedEvent]

    var debugDescription: String { "DiagnosticsLogSnapshot(<redacted>)" }
}

struct DiagnosticsExplorerAccess {
    let owner: ProtectedValueOwner
    let rootID: UUID
    let authorize: @MainActor (ExplorerQuery) async throws -> FileScope
}

struct DiagnosticsResourceAccess {
    let port: any ArtifactsPort
    // The owner retains the exact artifact read lease until inspect has returned.
    let withArtifact: @MainActor (DiagnosticsRead, @MainActor (ArtifactRef, ArchivePolicy) async throws -> BundleManifest)
        async throws -> BundleManifest
}

struct DiagnosticsExportAccess {
    let authorize: @MainActor (DiagnosticsRead, DiagnosticRevision, Set<SanitizedEventCategory>)
        async throws -> (DiagnosticExport, handoffID: UUID)
    let handoff: @MainActor (DiagnosticExport, ExportLease, UUID) async throws -> EffectReceipt
    let release: @MainActor (ExportLease) async -> Void
    var readOutcome: (@MainActor (DiagnosticExport, UUID) async throws -> EffectReceipt)?
}

struct DiagnosticsMaintenanceAccess {
    let authorize: @MainActor (MaintenanceRequest) async throws -> MaintenanceAuthorization
    let readOutcome: (@MainActor (MaintenanceRequest) async throws -> MaintenanceReceipt)?
    // Optional selections already confined to an owning cache, history or store.
    var selectedActions: @MainActor (DiagnosticsSelection) -> [MaintenanceAction] = { _ in [] }
}

/// App composition supplies current owner observations and capabilities. The app has no file,
/// log, vault, export destination or store authority of its own.
struct DiagnosticsAccess {
    let port: any DiagnosticsPort
    let selection: @MainActor () -> DiagnosticsSelection?
    let clock: any MonotonicClock
    var wallTime: @MainActor () -> Date = { Date() }
    // The owner bounds and drains any imported security-scoped read before returning.
    var readLog: (@MainActor (DiagnosticsRead, ConsoleLogSource) async throws -> DiagnosticsLogSnapshot)?
    var resources: DiagnosticsResourceAccess?
    var explorer: DiagnosticsExplorerAccess?
    var maintenance: DiagnosticsMaintenanceAccess?
    var export: DiagnosticsExportAccess?
}

private func diagnosticsFailure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
    Failure(classification: FailureClassification(
        domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
        code: code, phase: .observing, retry: certainty == .unknown ? .afterReconciliation : .never,
        effectCertainty: certainty, recoveryAction: certainty == .unknown ? .reconcileEffect : .none
    ))
}

struct DiagnosticsHealthModel: CustomDebugStringConvertible {
    private(set) var report: HealthReport?

    mutating func receive(_ report: HealthReport) {
        self.report = report
    }

    func readings(at now: Date) -> [(probe: HealthProbe, status: String)] {
        report?.observations.map { reading in
            let status: String
            switch reading.outcome {
            case .confirmed(let condition, _, let until):
                if now >= until { status = String(localized: "Out of date") }
                else { status = condition == .satisfied ? String(localized: "Confirmed") : String(localized: "Needs attention") }
            case .unavailable: status = String(localized: "Unavailable")
            case .stale: status = String(localized: "Out of date")
            case .partial: status = String(localized: "Partial result")
            case .unknown: status = String(localized: "Outcome unknown")
            }
            return (reading.probe, status)
        } ?? []
    }

    var debugDescription: String { "DiagnosticsHealthModel(<redacted>)" }
}

struct DiagnosticsLogModel: CustomDebugStringConvertible {
    private(set) var snapshot: DiagnosticsLogSnapshot?
    private(set) var settings = ConsoleLogSessionSettings()
    private(set) var search = ""
    private(set) var match = 0

    var matches: [Int] {
        guard let snapshot, !search.isEmpty else { return [] }
        return snapshot.events.indices.filter { label(for: snapshot.events[$0]).localizedCaseInsensitiveContains(search) }
    }

    var selectedMatch: Int? {
        let matches = matches
        return matches.indices.contains(match) ? matches[match] : nil
    }

    mutating func receive(_ snapshot: DiagnosticsLogSnapshot) {
        self.snapshot = snapshot
        settings = settings.selectingSource(snapshot.source)
        match = 0
    }

    mutating func clearEvents() {
        snapshot = nil
        settings = settings.selectingSource(.console)
        search = ""
        match = 0
    }

    mutating func setSearch(_ text: String) {
        guard text.utf8.prefix(SanitizedFileName.maximumUTF8Count + 1).count <= SanitizedFileName.maximumUTF8Count else {
            return
        }
        search = text
        match = 0
    }

    mutating func moveMatch(forward: Bool) {
        let count = matches.count
        guard count > 0 else { return }
        match = (match + (forward ? 1 : count - 1)) % count
    }

    mutating func setTimestamps(_ enabled: Bool) {
        settings = settings.settingShowTimestamp(enabled)
    }

    mutating func adjustFont(larger: Bool) {
        settings = larger ? settings.increasingFontSize() : settings.decreasingFontSize()
    }

    func label(for event: SanitizedEvent) -> String {
        let category: String
        switch event.category {
        case .operation: category = String(localized: "Operation")
        case .health: category = String(localized: "Health")
        case .maintenance: category = String(localized: "Maintenance")
        case .storage: category = String(localized: "Storage")
        }
        return String(localized: "\(category) · Event \(Int(event.code.rawValue))",
                      comment: "Diagnostic category and its public numeric event code.")
    }

    var debugDescription: String { "DiagnosticsLogModel(<redacted>)" }
}

struct DiagnosticsResourceModel: CustomDebugStringConvertible {
    private(set) var manifest: BundleManifest?

    mutating func receive(_ manifest: BundleManifest) {
        self.manifest = manifest
    }

    var debugDescription: String { "DiagnosticsResourceModel(<redacted>)" }
}

enum DiagnosticsFileChange: Hashable, CustomDebugStringConvertible {
    case copy(to: UUID, name: String?)
    case rename(String)
    case delete

    var debugDescription: String { "DiagnosticsFileChange(<redacted>)" }
}

struct DiagnosticsExplorerModel: CustomDebugStringConvertible {
    private(set) var directories: [ExplorerEntry] = []
    private(set) var entries: [ExplorerEntry] = []
    private(set) var selected: Set<UUID> = []
    private(set) var hasListing = false
    private(set) var needsRefresh = false

    mutating func receive(_ entries: [ExplorerEntry], in directories: [ExplorerEntry]) {
        self.directories = directories
        self.entries = entries
        selected = []
        hasListing = true
        needsRefresh = false
    }

    mutating func requireRefresh() {
        selected = []
        needsRefresh = true
    }

    mutating func select(_ id: UUID) {
        guard hasListing, !needsRefresh, entries.contains(where: { $0.reference.id == id }) else { return }
        if selected.remove(id) == nil, selected.count < MaintenanceRequest.maximumActions {
            selected.insert(id)
        }
    }

    func actions(for change: DiagnosticsFileChange) throws -> [MaintenanceAction] {
        let chosen = entries.filter { selected.contains($0.reference.id) }
        guard hasListing, !needsRefresh, !chosen.isEmpty else { throw diagnosticsFailure(.invalidInput) }
        switch change {
        case .rename(let rawName):
            guard chosen.count == 1, let entry = chosen.first else { throw diagnosticsFailure(.invalidInput) }
            let name = try SanitizedFileName(rawName)
            let occupied = entries.contains { Self.collisionKey($0.name) == Self.collisionKey(name) }
            guard !occupied else { throw diagnosticsFailure(.conflictingIdentity) }
            let ref = entry.reference
            return [.renameFile(id: MaintenanceActionID(rawValue: UUID()), fileID: ref.id, expectedRevision: ref.revision,
                                rootID: ref.rootID, owner: ref.owner, destinationName: name)]
        case .delete:
            return chosen.map {
                let ref = $0.reference
                return .deleteFile(id: MaintenanceActionID(rawValue: UUID()), fileID: ref.id, expectedRevision: ref.revision,
                                   rootID: ref.rootID, owner: ref.owner)
            }
        case .copy(let id, let rawName):
            guard let directory = entries.first(where: { $0.reference.id == id && $0.kind == .directory }),
                  !selected.contains(id), chosen.allSatisfy({ $0.kind == .file }),
                  rawName == nil || chosen.count == 1 else { throw diagnosticsFailure(.invalidInput) }
            let name = try rawName.map(SanitizedFileName.init)
            let names = chosen.map { name ?? $0.name }
            guard Set(names.map(Self.collisionKey)).count == names.count else {
                throw diagnosticsFailure(.conflictingIdentity)
            }
            return zip(chosen, names).map { entry, name in
                let ref = entry.reference
                return .copyFile(id: MaintenanceActionID(rawValue: UUID()), sourceID: ref.id, sourceRevision: ref.revision,
                                 destinationDirectoryID: directory.reference.id,
                                 destinationRevision: directory.reference.revision,
                                 rootID: ref.rootID, owner: ref.owner, destinationName: name)
            }
        }
    }

    private static func collisionKey(_ name: SanitizedFileName) -> String {
        name.value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    var debugDescription: String { "DiagnosticsExplorerModel(<redacted>)" }
}

@MainActor
final class DiagnosticsPresentation: ObservableObject {
    struct Review: Identifiable, CustomDebugStringConvertible {
        let id = UUID()
        let title: String
        let names: [SanitizedFileName]
        let destination: SanitizedFileName?
        let newName: SanitizedFileName?
        fileprivate let actions: [MaintenanceAction]
        fileprivate let admission: Admission

        var count: Int { actions.count }
        var debugDescription: String { "DiagnosticsMaintenanceReview(<redacted>)" }
    }

    @Published private var healthState = DiagnosticsHealthModel()
    @Published private var logState = DiagnosticsLogModel()
    @Published private var resourceState = DiagnosticsResourceModel()
    @Published private var explorerState = DiagnosticsExplorerModel()
    @Published private(set) var failure: FailureCode?
    @Published private(set) var busy = false
    @Published private(set) var exportConfirmed = false
    @Published private var pendingReview: Review?

    fileprivate struct Admission: Equatable {
        let scene: IdentityDecisionScene
        let selection: DiagnosticsSelection
    }

    private struct MaintenanceObservation {
        let request: MaintenanceRequest
        let admission: Admission
        let names: [SanitizedFileName]
        var receipt: MaintenanceReceipt?
        var unresolved: Bool {
            guard let receipt else { return true }
            return receipt.results.contains {
                switch $0.outcome {
                case .partial, .unknown: true
                case .committed, .failed: false
                }
            }
        }
    }

    private struct UnverifiedHandoff {
        let request: DiagnosticExport
        let handoffID: UUID
        let admission: Admission
    }

    private struct LogImport {
        let id = UUID()
        let admission: Admission
    }

    private let access: DiagnosticsAccess?
    private let scene: @MainActor () -> IdentityDecisionScene?
    private var presented: Admission?
    private var retained: Admission?
    private var lifetime = UUID()
    private var logImport: LogImport?
    @Published private var maintenance: MaintenanceObservation?
    @Published private var orphanedExport: UnverifiedHandoff?

    init(access: DiagnosticsAccess? = nil, scene: @escaping @MainActor () -> IdentityDecisionScene? = { nil }) {
        self.access = access
        self.scene = scene
    }

    var isAvailable: Bool { admission != nil }
    var hasLogs: Bool { isAvailable && access?.readLog != nil }
    var hasResources: Bool { isAvailable && access?.resources != nil }
    var hasExplorer: Bool { isAvailable && access?.explorer != nil }
    var canExport: Bool { isAvailable && access?.export != nil && orphanedExport == nil && !busy }
    var canMaintain: Bool {
        guard !busy, let current = admission, access?.maintenance != nil,
              maintenance?.unresolved != true else { return false }
        guard let lastGood = matchingMaintenance?.receipt?.lastGoodRevision else { return true }
        return current.selection.diagnosticRevision.rawValue >= lastGood.rawValue
    }
    var health: DiagnosticsHealthModel { isVisible ? healthState : DiagnosticsHealthModel() }
    var logs: DiagnosticsLogModel {
        var model = logState
        if !isVisible { model.clearEvents() }
        return model
    }
    var resources: DiagnosticsResourceModel { isVisible ? resourceState : DiagnosticsResourceModel() }
    var explorer: DiagnosticsExplorerModel { isVisible ? explorerState : DiagnosticsExplorerModel() }
    var recoveryRequired: Bool { maintenance?.unresolved == true || orphanedExport != nil }
    var canReadOutcome: Bool { matchingMaintenance != nil && access?.maintenance?.readOutcome != nil && !busy }
    var maintenanceResults: [MaintenanceActionResult] { matchingMaintenance?.receipt?.results ?? [] }
    var maintenanceNames: [SanitizedFileName] { matchingMaintenance?.names ?? [] }
    var canReadExportOutcome: Bool { matchingExport != nil && access?.export?.readOutcome != nil && !busy }
    var review: Review? { pendingReview?.admission == admission ? pendingReview : nil }

    private var admission: Admission? {
        guard let scene = scene(), let selection = access?.selection() else { return nil }
        return Admission(scene: scene, selection: selection)
    }
    private var isVisible: Bool { presented != nil && presented == admission }
    private var matchingMaintenance: MaintenanceObservation? {
        guard let maintenance, matchesCurrentScope(maintenance.admission) else { return nil }
        return maintenance
    }
    private var matchingExport: UnverifiedHandoff? {
        guard let orphanedExport, matchesCurrentScope(orphanedExport.admission) else { return nil }
        return orphanedExport
    }

    private func matchesCurrentScope(_ original: Admission) -> Bool {
        guard let current = admission else { return false }
        return original.scene.sceneID == current.scene.sceneID
            && original.scene.registration == current.scene.registration
            && original.selection.scope == current.selection.scope
            && original.selection.generations == current.selection.generations
    }

    func suspend() {
        lifetime = UUID()
        presented = nil
        logImport = nil
        dismissReview()
        failure = nil
        exportConfirmed = false
    }

    func dismissReview() { pendingReview = nil }

    func updateSearch(_ text: String) { logState.setSearch(text) }
    func moveLogMatch(forward: Bool) { logState.moveMatch(forward: forward) }
    func setTimestamps(_ enabled: Bool) { logState.setTimestamps(enabled) }
    func adjustFont(larger: Bool) { logState.adjustFont(larger: larger) }
    func selectFile(_ id: UUID) {
        if isVisible && !busy {
            dismissReview()
            explorerState.select(id)
        }
    }

    func readHealth() async {
        await run { access, read, validate in
            let scope = try HealthScope(operation: read.operation, context: read.context,
                                        probes: Self.probes(for: read.context.scope),
                                        expectedRevision: self.presented?.selection.diagnosticRevision,
                                        deadline: read.deadline)
            let report = try await access.port.health(scope)
            try validate()
            guard report.request == scope, report.revision == self.presented?.selection.diagnosticRevision else {
                throw diagnosticsFailure(.staleGeneration)
            }
            try report.validate(currentScope: read.context.scope, currentGenerations: read.context.generations,
                                wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
            self.healthState.receive(report)
        }
    }

    func healthReadings() -> [(probe: HealthProbe, status: String)] {
        health.readings(at: access?.wallTime() ?? Date())
    }

    func prepareLogImport() -> UUID? {
        guard !busy, hasLogs, let admission else { return nil }
        let selection = LogImport(admission: admission)
        logImport = selection
        return selection.id
    }

    func readLogs(_ source: ConsoleLogSource, importID: UUID? = nil) async {
        if case .imported = source {
            if let importID {
                guard let pending = logImport, pending.id == importID else {
                    failure = .staleGeneration
                    return
                }
                logImport = nil
                guard pending.admission == admission else {
                    failure = .staleGeneration
                    return
                }
            } else if logs.snapshot?.source != source {
                failure = .staleGeneration
                return
            }
        }
        await run { access, read, validate in
            guard let readLog = access.readLog else { throw diagnosticsFailure(.unavailable) }
            let snapshot = try await readLog(read, source)
            try validate()
            guard snapshot.read == read, snapshot.source == source,
                  snapshot.revision == self.presented?.selection.diagnosticRevision else {
                throw diagnosticsFailure(.staleGeneration)
            }
            guard snapshot.events.count <= DiagnosticExport.maximumEntries,
                  snapshot.byteCount <= DiagnosticExport.maximumByteCount else {
                throw diagnosticsFailure(.invalidInput)
            }
            self.logState.receive(snapshot)
        }
    }

    func readResources() async {
        await run { access, read, validate in
            guard let resources = access.resources else { throw diagnosticsFailure(.unavailable) }
            var entered = false
            var admittedManifest: BundleManifest?
            let manifest = try await resources.withArtifact(read) { artifact, policy in
                try validate()
                guard !entered, artifact.byteCount <= policy.compressedInputBytes else {
                    throw diagnosticsFailure(.invalidInput)
                }
                entered = true
                let result = try await resources.port.inspect(artifact, policy: policy)
                try validate()
                guard result.artifactID == artifact.id,
                      artifact.manifestID.map({ $0 == result.id }) ?? true,
                      result.expandedByteCount <= policy.totalExpandedBytes else {
                    throw diagnosticsFailure(.integrityFailure)
                }
                admittedManifest = result
                return result
            }
            try validate()
            guard manifest == admittedManifest else { throw diagnosticsFailure(.integrityFailure) }
            self.resourceState.receive(manifest)
        }
    }

    func readFiles(open id: UUID? = nil, back: Bool = false) async {
        guard !busy else { return }
        dismissReview()
        let opened = explorer.entries.first { $0.reference.id == id && $0.kind == .directory }
        if id != nil && (opened == nil || explorer.needsRefresh) {
            failure = .staleGeneration
            return
        }
        var directories = explorer.directories
        if let opened {
            guard directories.count < Int(ArchivePolicy.maximumPathDepth),
                  !directories.contains(where: { $0.reference.id == opened.reference.id }) else {
                failure = .invalidInput
                return
            }
            directories.append(opened)
        } else if back, !directories.isEmpty {
            directories.removeLast()
        }
        await run { access, read, validate in
            guard let explorer = access.explorer else { throw diagnosticsFailure(.unavailable) }
            let request = try ExplorerQuery(operation: read.operation, context: read.context,
                                            owner: explorer.owner, rootID: explorer.rootID,
                                            parentID: directories.last?.reference.id,
                                            maximumEntries: ExplorerQuery.maximumEntries, deadline: read.deadline)
            let capability = try await explorer.authorize(request)
            try validate()
            try request.validate(capability: capability, currentScope: read.context.scope,
                                 currentGenerations: read.context.generations,
                                 wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
            let entries = try await access.port.inspectFiles(request, capability: capability)
            try validate()
            try request.validate(capability: capability, currentScope: read.context.scope,
                                 currentGenerations: read.context.generations,
                                 wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
            try request.validate(entries)
            let ancestors = Set(directories.map(\.reference.id)).union([explorer.rootID])
            guard entries.allSatisfy({ !ancestors.contains($0.reference.id) }) else {
                throw diagnosticsFailure(.invalidInput)
            }
            self.explorerState.receive(entries, in: directories)
        }
    }

    func reviewFileChange(_ change: DiagnosticsFileChange) {
        pendingReview = nil
        failure = nil
        guard canMaintain, let current = admission, isVisible else {
            failure = .staleGeneration
            return
        }
        do {
            let actions = try explorer.actions(for: change)
            let names = explorer.entries.filter { explorer.selected.contains($0.reference.id) }.map(\.name)
            let title: String
            var destination: SanitizedFileName?
            var newName: SanitizedFileName?
            switch change {
            case .copy(let id, let name):
                title = "Copy Selected Files"
                destination = explorer.entries.first { $0.reference.id == id }?.name
                newName = try name.map(SanitizedFileName.init)
            case .rename(let name):
                title = "Rename Selected Item"
                newName = try SanitizedFileName(name)
            case .delete: title = "Delete Selected Items"
            }
            pendingReview = Review(title: title, names: names, destination: destination, newName: newName,
                                   actions: actions, admission: current)
        } catch {
            failure = Self.classify(error)
        }
    }

    func hasSelectedMaintenance() -> Bool {
        guard let current = admission, let owner = access?.maintenance else { return false }
        return !owner.selectedActions(current.selection).isEmpty
    }

    func reviewSelectedMaintenance() {
        guard canMaintain, let current = admission, let owner = access?.maintenance else { return }
        let actions = owner.selectedActions(current.selection)
        guard !actions.isEmpty, actions.count <= MaintenanceRequest.maximumActions else {
            failure = .invalidInput
            return
        }
        pendingReview = Review(title: "Review Owner Maintenance", names: [], destination: nil, newName: nil,
                               actions: actions, admission: current)
    }

    func confirmMaintenance(_ reviewID: UUID) async {
        guard let review, review.id == reviewID else {
            failure = .staleGeneration
            return
        }
        dismissReview()
        await maintain(review)
    }

    func readMaintenanceOutcome() async {
        guard let original = matchingMaintenance else { return }
        await run { access, _, validate in
            guard let read = access.maintenance?.readOutcome else { throw diagnosticsFailure(.unavailable) }
            let receipt = try await read(original.request)
            try validate()
            let verified = try Self.validate(receipt, for: original.request)
            for existing in original.receipt?.results ?? [] {
                switch existing.outcome {
                case .committed, .failed:
                    guard verified.results.contains(existing) else { throw diagnosticsFailure(.integrityFailure) }
                case .partial, .unknown:
                    break
                }
            }
            self.maintenance?.receipt = verified
        }
    }

    func readExportOutcome() async {
        guard let original = matchingExport else { return }
        await run { access, _, validate in
            guard let read = access.export?.readOutcome else { throw diagnosticsFailure(.unavailable) }
            let receipt = try await read(original.request, original.handoffID)
            try validate()
            try Self.validate(receipt, for: original.request)
            self.orphanedExport = nil
            self.exportConfirmed = true
        }
    }

    func exportDiagnostics() async {
        guard canExport else { return }
        exportConfirmed = false
        await run { access, read, validate in
            guard let owner = access.export, let current = self.presented else {
                throw diagnosticsFailure(.unavailable)
            }
            let revision = current.selection.diagnosticRevision
            let categories = Set(SanitizedEventCategory.allCases)
            let (request, handoffID) = try await owner.authorize(read, revision, categories)
            try validate()
            guard request.operation == read.operation, request.context == read.context,
                  request.revision == revision, request.deadline.instant <= read.deadline.instant,
                  request.categories == categories else { throw diagnosticsFailure(.invalidInput) }
            try request.validate(currentScope: read.context.scope, currentGenerations: read.context.generations,
                                 wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
            let lease = try await access.port.export(request)
            guard lease.operation == read.operation, lease.scope == read.context.scope,
                  lease.generations == read.context.generations else {
                throw diagnosticsFailure(.staleGeneration)
            }
            do {
                try validate()
                try request.validate(lease: lease, handoffID: handoffID, currentScope: read.context.scope,
                                     currentGenerations: read.context.generations,
                                     wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
                self.orphanedExport = UnverifiedHandoff(request: request, handoffID: handoffID, admission: current)
                let receipt = try await owner.handoff(request, lease, handoffID)
                try Self.validate(receipt, for: request)
                self.orphanedExport = nil
            } catch {
                await owner.release(lease)
                throw error
            }
            await owner.release(lease)
            try validate()
            self.exportConfirmed = true
        }
    }

    private func maintain(_ review: Review) async {
        guard canMaintain, review.admission == admission else {
            failure = .staleGeneration
            return
        }
        await run { access, read, validate in
            guard let owner = access.maintenance else { throw diagnosticsFailure(.unavailable) }
            let request = try MaintenanceRequest(operation: read.operation, context: read.context,
                                                 expectedRevision: review.admission.selection.diagnosticRevision,
                                                 actions: review.actions)
            let authorization = try await owner.authorize(request)
            try validate()
            try authorization.validate(request, currentScope: read.context.scope,
                                       currentGenerations: read.context.generations, consumedDecisionIDs: [],
                                       wallClockNow: access.wallTime(), monotonicNow: access.clock.now())
            self.maintenance = MaintenanceObservation(request: request, admission: review.admission, names: review.names)
            self.explorerState.requireRefresh()
            // Once admitted, cancellation is cooperative. Retain the owner's per-action evidence
            // even if the screen is gone. A missing or malformed receipt fences another attempt.
            let receipt = try await access.port.maintain(request, authorization: authorization)
            self.maintenance?.receipt = try Self.validate(receipt, for: request)
        }
    }

    private static func validate(_ receipt: MaintenanceReceipt, for request: MaintenanceRequest) throws -> MaintenanceReceipt {
        guard receipt.operation == request.operation, receipt.requestID == request.operation.requestID,
              receipt.scope == request.context.scope, receipt.generations == request.context.generations else {
            throw diagnosticsFailure(.staleGeneration)
        }
        let results = Dictionary(uniqueKeysWithValues: receipt.results.map { ($0.actionID, $0) })
        let ordered = request.actions.compactMap { results[$0.id] }
        return try MaintenanceReceipt(request: request, lastGoodRevision: receipt.lastGoodRevision, results: ordered)
    }

    private static func validate(_ receipt: EffectReceipt, for request: DiagnosticExport) throws {
        guard receipt.operationID == request.operation.operationID, receipt.scope == request.context.scope,
              receipt.generations == request.context.generations, receipt.certainty == .confirmed,
              receipt.evidence.level == .independentlyObserved
                || receipt.evidence.level == .cryptographicallyVerified else {
            throw diagnosticsFailure(.unknownOutcome, certainty: .unknown)
        }
    }

    private func run(
        _ body: (DiagnosticsAccess, DiagnosticsRead, @escaping @MainActor () throws -> Void) async throws -> Void
    ) async {
        guard !busy, let access, let current = admission else { return }
        if retained?.selection != current.selection || retained.map({ !matchesCurrentScope($0) }) == true {
            discardReadings()
        }
        presented = current
        retained = current
        let started = lifetime
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let operation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()),
                                              requestID: RequestID(UUID()))
            let duration: UInt64 = 120_000_000_000
            let context = try FrozenContext(operationID: operation.operationID, scope: current.selection.scope,
                                            configurationRevision: current.selection.configurationRevision,
                                            generations: current.selection.generations,
                                            deadline: OperationDeadline(instant: access.wallTime().addingTimeInterval(120)),
                                            interactionPolicy: .foreground)
            let deadline = try MonotonicDeadline.after(nanoseconds: duration, using: access.clock)
            let read = DiagnosticsRead(operation: operation, context: context, deadline: deadline)
            let validate: @MainActor () throws -> Void = {
                try Task.checkCancellation()
                guard self.lifetime == started, self.admission == current else {
                    throw diagnosticsFailure(.staleGeneration)
                }
                guard !deadline.isExpired(at: access.clock.now()), !context.isExpired(at: access.wallTime()) else {
                    throw diagnosticsFailure(.deadlineExceeded)
                }
            }
            try validate()
            try await body(access, read, validate)
        } catch {
            if lifetime == started, admission == current { failure = Self.classify(error) }
        }
    }

    private func discardReadings() {
        healthState = DiagnosticsHealthModel()
        logState.clearEvents()
        resourceState = DiagnosticsResourceModel()
        explorerState = DiagnosticsExplorerModel()
        pendingReview = nil
        failure = nil
        exportConfirmed = false
    }

    static func classify(_ error: Error) -> FailureCode {
        if let failure = error as? Failure { return failure.code }
        return error is CancellationError ? .cancelled : .unavailable
    }

    private static func probes(for scope: Scope) -> [HealthProbe] {
        var probes: [HealthProbe] = [.storage, .configuration]
        if scope.accountID != nil { probes.append(.account) }
        if scope.teamID != nil { probes.append(.certificate) }
        if scope.deviceID != nil { probes += [.device, .route, .backend] }
        return probes
    }
}
