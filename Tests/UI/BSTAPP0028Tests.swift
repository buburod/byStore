import ByStoreDomain
import Foundation
import XCTest
@testable import ByStore

@MainActor
final class BSTAPP0028Tests: XCTestCase {
    func testOwnerHealthSeparatesObservedPartialAndUnknownAndPreservesLastGoodOnFailure() async throws {
        let fixture = try DiagnosticsFixture()
        await fixture.presentation.readHealth()
        let health = try XCTUnwrap(fixture.presentation.health.report)
        XCTAssertEqual(health.request.probes, [.storage, .configuration, .account, .certificate, .device, .route, .backend])
        XCTAssertEqual(fixture.presentation.healthReadings().map(\.status),
                       ["Confirmed", "Partial result", "Unavailable", "Unavailable", "Unavailable", "Unavailable", "Outcome unknown"])

        fixture.returnForeignHealth = true
        await fixture.presentation.readHealth()
        XCTAssertEqual(fixture.presentation.failure, .staleGeneration)
        XCTAssertEqual(fixture.presentation.health.report, health)
        fixture.wallTime = fixture.wallTime.addingTimeInterval(301)
        XCTAssertEqual(fixture.presentation.healthReadings().first?.status, "Out of date")
    }

    func testHealthReadRejectsTimeoutCancellationAndLostScopeBeforePublishing() async throws {
        for reason in [FailureCode.deadlineExceeded, .cancelled, .staleGeneration] {
            let fixture = try DiagnosticsFixture()
            let gate = DiagnosticsGate()
            fixture.healthGate = gate
            let task = Task { await fixture.presentation.readHealth() }
            await gate.waitUntilEntered()
            switch reason {
            case .deadlineExceeded: fixture.clock.advance()
            case .cancelled: task.cancel()
            default: fixture.activeScene = nil
            }
            gate.open()
            await task.value

            XCTAssertNil(fixture.presentation.health.report)
            XCTAssertEqual(fixture.presentation.failure, reason == .staleGeneration ? nil : reason)
            XCTAssertEqual(fixture.healthReads, 1)
            XCTAssertFalse(fixture.presentation.busy)
        }
    }

    func testLogSettingsAreSessionOwnedAndOversizedOrForeignImportsPreserveLastGood() async throws {
        let fixture = try DiagnosticsFixture()
        let presentation = fixture.presentation
        XCTAssertEqual(presentation.logs.settings, ConsoleLogSessionSettings())
        await presentation.readLogs(.widget)
        presentation.setTimestamps(true)
        presentation.updateSearch("event 1")
        for _ in 0..<40 { presentation.adjustFont(larger: true) }
        XCTAssertEqual(presentation.logs.settings.fontSize, ConsoleLogSessionSettings.maximumFontSize)
        XCTAssertEqual(presentation.logs.matches, [0, 1])
        presentation.moveLogMatch(forward: true)
        XCTAssertEqual(presentation.logs.selectedMatch, 1)
        presentation.moveLogMatch(forward: true)
        XCTAssertEqual(presentation.logs.selectedMatch, 0)
        presentation.moveLogMatch(forward: false)
        XCTAssertEqual(presentation.logs.selectedMatch, 1)

        let source = try ConsoleLogSource.imported(url: ImportedLogFileReference(
            url: URL(fileURLWithPath: "/private/\(DiagnosticsFixture.privateMarker).log")))
        fixture.logBytes = DiagnosticExport.maximumByteCount + 1
        await presentation.readLogs(source, importID: try XCTUnwrap(presentation.prepareLogImport()))
        XCTAssertEqual(presentation.failure, .invalidInput)
        XCTAssertEqual(presentation.logs.settings.activeSource, .widget)
        XCTAssertEqual(presentation.logs.selectedMatch, 1)
        XCTAssertEqual(presentation.logs.snapshot?.events.count, 3)

        fixture.logBytes = DiagnosticExport.maximumByteCount
        fixture.returnForeignLog = true
        await presentation.readLogs(source, importID: try XCTUnwrap(presentation.prepareLogImport()))
        XCTAssertEqual(presentation.failure, .staleGeneration)
        XCTAssertEqual(presentation.logs.settings.activeSource, .widget)
        fixture.returnForeignLog = false
        await presentation.readLogs(source, importID: try XCTUnwrap(presentation.prepareLogImport()))
        XCTAssertEqual(presentation.logs.settings.activeSource, source)
        XCTAssertTrue(presentation.logs.settings.showTimestamp)
        XCTAssertEqual(presentation.logs.search, "event 1")
        XCTAssertEqual(presentation.logs.selectedMatch, 0)
        for _ in 0..<40 { presentation.adjustFont(larger: false) }
        XCTAssertEqual(presentation.logs.settings.fontSize, ConsoleLogSessionSettings.minimumFontSize)
        XCTAssertFalse(String(reflecting: presentation.logs).contains(DiagnosticsFixture.privateMarker))
        XCTAssertFalse(String(reflecting: presentation.logs.snapshot).contains(DiagnosticsFixture.privateMarker))
    }

    func testResourceInspectionRejectsDifferentArtifactAndPreservesTheLastVerifiedManifest() async throws {
        let fixture = try DiagnosticsFixture()
        await fixture.presentation.readResources()
        let successful = try XCTUnwrap(fixture.presentation.resources.manifest)
        XCTAssertEqual(successful.targets.first?.resources.count, 1)

        fixture.returnForeignManifest = true
        await fixture.presentation.readResources()
        XCTAssertEqual(fixture.presentation.failure, .integrityFailure)
        XCTAssertEqual(fixture.presentation.resources.manifest, successful)
        XCTAssertFalse(String(reflecting: fixture.presentation.resources).contains(DiagnosticsFixture.privateMarker))
    }

    func testReturningToSameScopeRetainsLogSessionWhenAReplacementIsRejected() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        let scene = try XCTUnwrap(fixture.activeScene)
        await model.readLogs(.widget)
        model.updateSearch("event 1")
        model.setTimestamps(true)
        fixture.activeScene = nil
        model.suspend()
        XCTAssertNil(model.logs.snapshot)

        fixture.activeScene = IdentityDecisionScene(sceneID: scene.sceneID, registration: scene.registration, activitySequence: 2)
        fixture.logBytes = DiagnosticExport.maximumByteCount + 1
        await model.readLogs(.console)
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertEqual(model.logs.settings.activeSource, .widget)
        XCTAssertEqual(model.logs.search, "event 1")
        XCTAssertTrue(model.logs.settings.showTimestamp)
        XCTAssertEqual(model.logs.snapshot?.events.count, 3)

        fixture.advanceConfiguration()
        await model.readLogs(.console)
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertNil(model.logs.snapshot)
        XCTAssertEqual(model.logs.search, "")
    }

    func testImportedLogSelectionCannotMoveToAReplacementScope() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        let imported = try ImportedLogFileReference(url: URL(fileURLWithPath: "/private/\(DiagnosticsFixture.privateMarker)"))
        await model.readLogs(.console)
        let original = try XCTUnwrap(model.prepareLogImport())
        fixture.advanceConfiguration()
        await model.readLogs(.imported(url: imported), importID: original)
        XCTAssertEqual(model.failure, .staleGeneration)
        XCTAssertNil(model.logs.snapshot)
        XCTAssertEqual(fixture.logReads, [.console])

        let current = try XCTUnwrap(model.prepareLogImport())
        await model.readLogs(.imported(url: imported), importID: current)
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.logs.snapshot?.source, .imported(url: imported))
        await model.readLogs(.imported(url: imported), importID: current)
        XCTAssertEqual(model.failure, .staleGeneration)
        XCTAssertEqual(fixture.logReads, [.console, .imported(url: imported)])
        await model.readLogs(.imported(url: imported))
        XCTAssertNil(model.failure)
        XCTAssertEqual(fixture.logReads, [.console, .imported(url: imported), .imported(url: imported)])
    }

    func testExplorerConfinesSelectionAndChecksCapabilityAfterAwait() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        fixture.returnForeignFileScope = true
        await model.readFiles()
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertEqual(fixture.fileReads, 0)
        fixture.returnForeignFileScope = false

        await model.readFiles()
        XCTAssertEqual(model.explorer.entries.count, 4)
        model.selectFile(DiagnosticsFixture.uuid(99))
        XCTAssertTrue(model.explorer.selected.isEmpty)
        model.selectFile(fixture.firstFile)
        XCTAssertEqual(model.explorer.selected, [fixture.firstFile])
        await model.readFiles(open: fixture.firstFile)
        XCTAssertEqual(model.failure, .staleGeneration)
        XCTAssertEqual(model.explorer.selected, [fixture.firstFile])

        await model.readFiles(open: fixture.directory)
        XCTAssertEqual(model.explorer.directories.map(\.reference.id), [fixture.directory])
        XCTAssertTrue(model.explorer.selected.isEmpty)
        XCTAssertTrue(model.explorer.entries.isEmpty)
        await model.readFiles(back: true)
        XCTAssertTrue(model.explorer.directories.isEmpty)

        let original = model.explorer.entries
        fixture.duplicateFile = true
        await model.readFiles()
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertEqual(model.explorer.entries, original)
        XCTAssertFalse(String(reflecting: model.explorer).contains(DiagnosticsFixture.privateMarker))
    }

    func testRenameAndCopyUseExactEntriesAndConflictsRequireAnExplicitNewReview() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        model.selectFile(fixture.firstFile)
        model.reviewFileChange(.rename("OTHER.log"))
        XCTAssertEqual(model.failure, .conflictingIdentity)
        XCTAssertNil(model.review)
        model.reviewFileChange(.rename("../invalid"))
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertEqual(fixture.maintenanceRequests.count, 0)

        model.reviewFileChange(.rename("renewed.log"))
        let rename = try XCTUnwrap(model.review)
        XCTAssertEqual(rename.names.map(\.value), [DiagnosticsFixture.privateMarker])
        await model.confirmMaintenance(rename.id)
        let request = try XCTUnwrap(fixture.maintenanceRequests.last)
        guard case .renameFile(_, let file, let revision, let root, let owner, let name) = request.actions.first else {
            return XCTFail("Expected exact rename request")
        }
        XCTAssertEqual(file, fixture.firstFile)
        XCTAssertEqual(revision, 3)
        XCTAssertEqual(root, fixture.root)
        XCTAssertEqual(owner, .diagnostics)
        XCTAssertEqual(name.value, "renewed.log")
        XCTAssertFalse(model.canMaintain)
        fixture.readCommittedRevision()

        await model.readFiles()
        model.selectFile(fixture.firstFile)
        fixture.maintenanceFailure = .conflictingIdentity
        model.reviewFileChange(.copy(to: fixture.directory, name: nil))
        await model.confirmMaintenance(try XCTUnwrap(model.review).id)
        XCTAssertEqual(fixture.maintenanceRequests.count, 2)
        XCTAssertEqual(model.maintenanceResults.first?.outcome, .failed(fixture.failure(.conflictingIdentity)))
        XCTAssertTrue(model.explorer.needsRefresh)
        XCTAssertFalse(model.recoveryRequired)
        model.reviewFileChange(.copy(to: fixture.directory, name: "copy.log"))
        XCTAssertNil(model.review)

        await model.readFiles()
        model.selectFile(fixture.firstFile)
        fixture.maintenanceFailure = nil
        model.reviewFileChange(.copy(to: fixture.directory, name: "copy.log"))
        await model.confirmMaintenance(try XCTUnwrap(model.review).id)
        guard case .copyFile(_, let source, let sourceRevision, let directory, let destinationRevision,
                             _, _, let copiedName) = fixture.maintenanceRequests.last?.actions.first else {
            return XCTFail("Expected exact copy request")
        }
        XCTAssertEqual(source, fixture.firstFile)
        XCTAssertEqual(sourceRevision, 3)
        XCTAssertEqual(directory, fixture.directory)
        XCTAssertEqual(destinationRevision, 4)
        XCTAssertEqual(copiedName.value, "copy.log")
    }

    func testDeleteRequiresCurrentReviewAndOwnerRefusesAnActiveLease() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        model.selectFile(fixture.firstFile)
        model.reviewFileChange(.delete)
        let originalReview = try XCTUnwrap(model.review)
        model.dismissReview()
        await model.confirmMaintenance(originalReview.id)
        XCTAssertTrue(fixture.maintenanceRequests.isEmpty)

        model.reviewFileChange(.delete)
        let stale = try XCTUnwrap(model.review)
        fixture.advanceConfiguration()
        await model.confirmMaintenance(stale.id)
        XCTAssertEqual(model.failure, .staleGeneration)
        XCTAssertTrue(fixture.maintenanceRequests.isEmpty)

        await model.readFiles()
        model.selectFile(fixture.firstFile)
        model.reviewFileChange(.delete)
        fixture.activeLease = fixture.firstFile
        await model.confirmMaintenance(try XCTUnwrap(model.review).id)
        XCTAssertEqual(model.maintenanceResults.first?.outcome, .failed(fixture.failure(.unavailable)))
        XCTAssertEqual(fixture.committedFiles, [])
        XCTAssertEqual(fixture.maintenanceRequests.count, 1)
        XCTAssertFalse(model.recoveryRequired)
    }

    func testLostSceneDuringAuthorizationDoesNotDispatchMaintenance() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        model.selectFile(fixture.firstFile)
        model.reviewFileChange(.delete)
        let review = try XCTUnwrap(model.review)
        let gate = DiagnosticsGate()
        fixture.approvalGate = gate
        let task = Task { await model.confirmMaintenance(review.id) }
        await gate.waitUntilEntered()
        fixture.activeScene = nil
        model.suspend()
        gate.open()
        await task.value
        XCTAssertTrue(fixture.maintenanceRequests.isEmpty)
        XCTAssertTrue(model.explorer.entries.isEmpty)
    }

    func testCancelledBulkKeepsConfirmedPartialAndCancelledActionReceiptsAndReconcilesOriginalOnly() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        for id in fixture.fileIDs { model.selectFile(id) }
        model.reviewFileChange(.delete)
        let review = try XCTUnwrap(model.review)
        let gate = DiagnosticsGate()
        fixture.maintenanceGate = gate
        let task = Task { await model.confirmMaintenance(review.id) }
        await gate.waitUntilEntered()
        task.cancel()
        gate.open()
        await task.value

        XCTAssertEqual(fixture.maintenanceRequests.count, 1)
        XCTAssertEqual(fixture.committedFiles, [fixture.firstFile])
        XCTAssertTrue(model.recoveryRequired)
        XCTAssertFalse(model.canMaintain)
        let outcomes = model.maintenanceResults.map(\.outcome)
        guard outcomes.count == 3 else { return XCTFail("Expected three action receipts") }
        guard case .committed = outcomes[0], case .partial(_, let effect) = outcomes[1],
              case .failed(let cancelled) = outcomes[2] else { return XCTFail("Expected individual outcomes") }
        XCTAssertEqual(effect, fixture.recoveryEffect)
        XCTAssertEqual(cancelled.code, .cancelled)
        await model.confirmMaintenance(review.id)
        XCTAssertEqual(fixture.maintenanceRequests.count, 1)

        fixture.reconcileWithDifferentCommittedEvidence = true
        await model.readMaintenanceOutcome()
        XCTAssertEqual(model.failure, .integrityFailure)
        XCTAssertEqual(model.maintenanceResults.map(\.outcome), outcomes)
        fixture.reconcileWithDifferentCommittedEvidence = false
        fixture.readCommittedRevision()
        await model.readMaintenanceOutcome()
        XCTAssertEqual(fixture.reconciledRequests, [fixture.maintenanceRequests[0], fixture.maintenanceRequests[0]])
        XCTAssertFalse(model.recoveryRequired)
        XCTAssertTrue(model.canMaintain)
        XCTAssertEqual(model.maintenanceResults.first?.outcome, outcomes.first)
        XCTAssertEqual(model.maintenanceResults.last?.outcome, outcomes.last)
    }

    func testThrownStorageFailureFencesReplayAndKeepsOriginalRequestAvailableForReadback() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        model.selectFile(fixture.firstFile)
        fixture.storageFails = true
        model.reviewFileChange(.delete)
        await model.confirmMaintenance(try XCTUnwrap(model.review).id)

        XCTAssertEqual(model.failure, .persistenceFailure)
        XCTAssertTrue(model.recoveryRequired)
        XCTAssertFalse(model.canMaintain)
        XCTAssertEqual(model.explorer.entries.count, 4)
        XCTAssertTrue(model.maintenanceResults.isEmpty)
        await model.readMaintenanceOutcome()
        XCTAssertEqual(fixture.reconciledRequests, fixture.maintenanceRequests)
        XCTAssertFalse(model.recoveryRequired)
    }

    func testOutOfOrderOwnerReceiptKeepsOutcomesAttributedToReviewedItems() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        await model.readFiles()
        for id in fixture.fileIDs { model.selectFile(id) }
        fixture.reverseReceipt = true
        model.reviewFileChange(.delete)
        await model.confirmMaintenance(try XCTUnwrap(model.review).id)
        let request = try XCTUnwrap(fixture.maintenanceRequests.first)
        XCTAssertEqual(model.maintenanceResults.map(\.actionID), request.actions.map(\.id))
        XCTAssertEqual(model.maintenanceNames.map(\.value), [DiagnosticsFixture.privateMarker, "other.log", "last.log"])
    }

    func testProtectedExportRequiresExactConsentAndLeaseAndReleasesOnlyItsOwnStage() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        fixture.approveExport = false
        await model.exportDiagnostics()
        XCTAssertEqual(model.failure, .userRejected)
        XCTAssertEqual(fixture.exportRequests.count, 0)
        fixture.approveExport = true
        fixture.foreignHandoff = true
        await model.exportDiagnostics()
        XCTAssertEqual(model.failure, .invalidInput)
        XCTAssertEqual(fixture.releasedExports.count, 1)
        XCTAssertEqual(fixture.handoffCount, 0)
        XCTAssertFalse(model.exportConfirmed)

        fixture.foreignHandoff = false
        await model.exportDiagnostics()
        XCTAssertEqual(fixture.handoffCount, 1)
        XCTAssertEqual(fixture.releasedExports.count, 2)
        XCTAssertFalse(model.canReadExportOutcome)
        XCTAssertTrue(model.exportConfirmed)
        XCTAssertFalse(model.recoveryRequired)
        XCTAssertEqual(fixture.exportRequests.last?.protection.mode, .sanitized)
        XCTAssertEqual(fixture.exportRequests.last?.protection.format, .diagnosticsArchive)
    }

    func testCancelledProtectedExportDoesNotHandoffAndUncertainHandoffCannotRepeat() async throws {
        let fixture = try DiagnosticsFixture()
        let model = fixture.presentation
        let gate = DiagnosticsGate()
        fixture.exportGate = gate
        let task = Task { await model.exportDiagnostics() }
        await gate.waitUntilEntered()
        task.cancel()
        gate.open()
        await task.value
        XCTAssertEqual(model.failure, .cancelled)
        XCTAssertEqual(fixture.handoffCount, 0)
        XCTAssertEqual(fixture.releasedExports.count, 1)
        fixture.exportGate = nil

        fixture.unknownHandoff = true
        await model.exportDiagnostics()
        XCTAssertEqual(model.failure, .unknownOutcome)
        XCTAssertTrue(model.recoveryRequired)
        XCTAssertFalse(model.exportConfirmed)
        XCTAssertFalse(model.canExport)
        await model.exportDiagnostics()
        XCTAssertEqual(fixture.handoffCount, 1)
        XCTAssertEqual(fixture.releasedExports.count, 2)
        XCTAssertTrue(model.canReadExportOutcome)
        fixture.unknownHandoff = false
        await model.readExportOutcome()
        XCTAssertEqual(fixture.reconciledExports, Array(fixture.exportRequests.suffix(1)))
        XCTAssertTrue(model.exportConfirmed)
        XCTAssertFalse(model.recoveryRequired)
    }
}

@MainActor
private final class DiagnosticsGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?
    private var entered = false

    func hold() async {
        entered = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { waiting = $0 }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { arrival = $0 } }
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }
}

private final class DiagnosticsTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 20)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance() { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: 200_000_000_000) } }
}

@MainActor
private final class DiagnosticsFixture: DiagnosticsPort, ArtifactsPort {
    static let privateMarker = "fixture-private-report.log"
    let clock = DiagnosticsTestClock()
    var wallTime = Date(timeIntervalSince1970: 100)
    var activeScene: IdentityDecisionScene?
    let scope: Scope
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), team: TeamGeneration(rawValue: 2),
                                         device: DeviceGeneration(rawValue: 3))
    var configurationRevision = ConfigurationRevision(rawValue: 1)
    var diagnosticRevision = DiagnosticRevision(rawValue: 2)
    let root = DiagnosticsFixture.uuid(10)
    let directory = DiagnosticsFixture.uuid(11)
    let firstFile = DiagnosticsFixture.uuid(12)
    let recoveryEffect = EffectID(DiagnosticsFixture.uuid(71))
    var fileIDs: [UUID] { [firstFile, Self.uuid(13), Self.uuid(14)] }
    var healthGate: DiagnosticsGate?
    var approvalGate: DiagnosticsGate?
    var maintenanceGate: DiagnosticsGate?
    var exportGate: DiagnosticsGate?
    var returnForeignHealth = false
    var returnForeignLog = false
    var returnForeignManifest = false
    var returnForeignFileScope = false
    var reverseReceipt = false
    var duplicateFile = false
    var storageFails = false
    var approveExport = true
    var foreignHandoff = false
    var unknownHandoff = false
    var reconcileWithDifferentCommittedEvidence = false
    var logBytes: UInt64 = 128
    var healthReads = 0
    var logReads: [ConsoleLogSource] = []
    var fileReads = 0
    var handoffCount = 0
    var maintenanceFailure: FailureCode?
    var activeLease: UUID?
    var committedFiles: [UUID] = []
    var maintenanceRequests: [MaintenanceRequest] = []
    var reconciledRequests: [MaintenanceRequest] = []
    var exportRequests: [DiagnosticExport] = []
    var releasedExports: [ExportLease] = []
    var reconciledExports: [DiagnosticExport] = []
    private var previousReceipt: MaintenanceReceipt?

    lazy var presentation = makePresentation()

    init() throws {
        scope = try Scope(installationID: InstallationID(Self.uuid(1)), accountID: AccountID(Self.uuid(2)),
                          teamID: AppleTeamID(rawValue: "FIXTURE123"), deviceID: DeviceID(Self.uuid(3)))
        activeScene = IdentityDecisionScene(sceneID: ScenePresentationID(Self.uuid(4)),
                                           registration: SceneRegistrationIdentity(generation: 1, nonce: Self.uuid(5)),
                                           activitySequence: 1)
    }

    private func selection() -> DiagnosticsSelection {
        DiagnosticsSelection(scope: scope, generations: generations, configurationRevision: configurationRevision,
                             diagnosticRevision: diagnosticRevision)
    }

    func advanceConfiguration() { configurationRevision = ConfigurationRevision(rawValue: 2) }
    func readCommittedRevision() { diagnosticRevision = DiagnosticRevision(rawValue: 3) }

    private func makePresentation() -> DiagnosticsPresentation {
        let access = DiagnosticsAccess(
            port: self, selection: { [unowned self] in selection() }, clock: clock, wallTime: { [unowned self] in wallTime },
            readLog: { [unowned self] read, source in try logs(read, source) },
            resources: DiagnosticsResourceAccess(port: self, withArtifact: { [unowned self] _, read in
                try await read(artifact(7), ArchivePolicy())
            }),
            explorer: DiagnosticsExplorerAccess(owner: .diagnostics, rootID: root, authorize: { [unowned self] query in
                try FileScope(rootID: returnForeignFileScope ? Self.uuid(99) : query.rootID, owner: query.owner,
                              operation: query.operation, scope: query.context.scope, generations: query.context.generations,
                              allowedActions: [.enumerate], deadline: query.deadline)
            }),
            maintenance: DiagnosticsMaintenanceAccess(
                authorize: { [unowned self] request in try await authorize(request) },
                readOutcome: { [unowned self] request in try readOutcome(request) }
            ),
            export: DiagnosticsExportAccess(
                authorize: { [unowned self] read, revision, categories in try authorize(read, revision, categories) },
                handoff: { [unowned self] request, lease, handoffID in
                    handoffCount += 1
                    XCTAssertEqual(lease.handoffID, handoffID)
                    return effect(for: request.operation, context: request.context, id: EffectID(handoffID),
                                  certainty: unknownHandoff ? .unknown : .confirmed)
                },
                release: { [unowned self] lease in releasedExports.append(lease) },
                readOutcome: { [unowned self] request, handoffID in
                    reconciledExports.append(request)
                    return effect(for: request.operation, context: request.context, id: EffectID(handoffID),
                                  certainty: unknownHandoff ? .unknown : .confirmed)
                }
            )
        )
        return DiagnosticsPresentation(access: access, scene: { [unowned self] in activeScene })
    }

    private func logs(_ read: DiagnosticsRead, _ source: ConsoleLogSource) throws -> DiagnosticsLogSnapshot {
        logReads.append(source)
        let events = try [10, 11, 24].map { code in
            try SanitizedEvent(category: .operation, code: SanitizedEventCode(rawValue: UInt16(code)),
                               correlation: read.operation, occurredAt: wallTime)
        }
        return DiagnosticsLogSnapshot(read: read, source: source,
                                      revision: returnForeignLog ? DiagnosticRevision(rawValue: 12) : diagnosticRevision,
                                      byteCount: logBytes, events: events)
    }

    func record(_ event: SanitizedEvent) async throws { XCTFail("Presentation must not record its own events") }

    func health(_ request: HealthScope) async throws -> HealthReport {
        healthReads += 1
        if let healthGate { await healthGate.hold() }
        let outgoing = try returnForeignHealth ? HealthScope(operation: request.operation, context: request.context,
            probes: Array(request.probes.reversed()), expectedRevision: request.expectedRevision, deadline: request.deadline) : request
        let observedAt = Date(timeIntervalSince1970: 98)
        let observation = Observation(id: ObservationID(Self.uuid(30)), operationID: outgoing.operation.operationID,
                                      scope: scope, generations: generations, subjectIDs: [], observedAt: observedAt,
                                      evidence: RedactedEvidence(level: .independentlyObserved))
        let observations = try request.probes.map { probe in
            let outcome: DiagnosticObservationOutcome
            switch probe {
            case .storage: outcome = .confirmed(.satisfied, observation: observation, validUntil: wallTime.addingTimeInterval(300))
            case .configuration: outcome = .partial(failure(.partialEffect, certainty: .partial))
            case .backend: outcome = .unknown(failure(.unknownOutcome, certainty: .unknown))
            default: outcome = .unavailable(failure(.unavailable))
            }
            return try DiagnosticObservation(probe: probe, outcome: outcome)
        }
        return try HealthReport(request: outgoing, revision: diagnosticRevision, observations: observations)
    }

    func inspectFiles(_ query: ExplorerQuery, capability: FileScope) async throws -> [ExplorerEntry] {
        fileReads += 1
        guard query.parentID == nil else { return [] }
        let ids = fileIDs + [directory]
        let names = [Self.privateMarker, "other.log", "last.log", "Reports"]
        let files = try zip(ids, names).map { id, name in
            let reference = try ProtectedFileReference(id: id, rootID: query.rootID, owner: query.owner,
                                                       operation: query.operation, scope: scope, generations: generations,
                                                       digest: digest(8), byteCount: 1, revision: id == directory ? 4 : 3)
            return try ExplorerEntry(reference: reference, parentID: nil, name: SanitizedFileName(name),
                                     kind: id == directory ? .directory : .file, for: query)
        }
        return duplicateFile ? files + Array(files.prefix(1)) : files
    }

    private func authorize(_ request: MaintenanceRequest) async throws -> MaintenanceAuthorization {
        if let approvalGate { await approvalGate.hold() }
        let deadline = try MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: clock)
        let decision = try DecisionRequest(id: DecisionID(Self.uuid(60)), operationID: request.operation.operationID,
                                           attemptID: request.operation.attemptID, generations: generations, deadline: deadline,
                                           choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: request.operation.operationID,
                                    attemptID: request.operation.attemptID, generations: generations, choice: .approve)
        let capability = try FileScope(rootID: root, owner: .diagnostics, operation: request.operation, scope: scope,
                                       generations: generations, allowedActions: [.copy, .rename, .delete], deadline: deadline)
        return try MaintenanceAuthorization(operation: request.operation, context: request.context, authority: request.authority,
                                            authorizedActionIDs: Set(request.actions.map(\.id)), decisionRequest: decision,
                                            answer: answer, fileScope: capability)
    }

    func maintain(_ request: MaintenanceRequest, authorization: MaintenanceAuthorization) async throws -> MaintenanceReceipt {
        maintenanceRequests.append(request)
        if storageFails { throw failure(.persistenceFailure) }
        if let maintenanceGate { await maintenanceGate.hold() }
        let outcomes = try request.actions.enumerated().map { index, action in
            let outcome: MaintenanceActionOutcome
            if case .deleteFile(_, let id, _, _, _) = action, id == activeLease {
                outcome = .failed(failure(.unavailable))
            } else if let maintenanceFailure {
                outcome = .failed(failure(maintenanceFailure))
            } else if index == 1, Task.isCancelled {
                outcome = .partial(failure(.partialEffect, certainty: .partial), recoveryEffectID: recoveryEffect)
            } else if index > 1, Task.isCancelled {
                outcome = .failed(failure(.cancelled, certainty: .cancelled))
            } else {
                if case .deleteFile(_, let id, _, _, _) = action { committedFiles.append(id) }
                outcome = .committed(effect(for: request.operation, context: request.context, id: EffectID(Self.uuid(70))),
                                     revision: DiagnosticRevision(rawValue: request.expectedRevision.rawValue + 1))
            }
            return try MaintenanceActionResult(actionID: action.id, outcome: outcome)
        }
        let committed = outcomes.contains { if case .committed = $0.outcome { true } else { false } }
        let receipt = try MaintenanceReceipt(request: request,
                                             lastGoodRevision: committed
                                                ? DiagnosticRevision(rawValue: request.expectedRevision.rawValue + 1)
                                                : request.expectedRevision,
                                             results: reverseReceipt ? Array(outcomes.reversed()) : outcomes)
        previousReceipt = receipt
        return receipt
    }

    private func readOutcome(_ request: MaintenanceRequest) throws -> MaintenanceReceipt {
        reconciledRequests.append(request)
        let outcomes = try request.actions.map { action in
            if let original = previousReceipt?.results.first(where: { $0.actionID == action.id }) {
                switch original.outcome {
                case .committed where !reconcileWithDifferentCommittedEvidence, .failed: return original
                case .committed, .partial, .unknown: break
                }
            }
            return try MaintenanceActionResult(actionID: action.id, outcome: .failed(failure(.unavailable)))
        }
        let committed = outcomes.contains { if case .committed = $0.outcome { true } else { false } }
        return try MaintenanceReceipt(request: request,
                                      lastGoodRevision: committed
                                        ? DiagnosticRevision(rawValue: request.expectedRevision.rawValue + 1)
                                        : request.expectedRevision,
                                      results: outcomes)
    }

    private func authorize(_ read: DiagnosticsRead, _ revision: DiagnosticRevision, _ categories: Set<SanitizedEventCategory>)
        throws -> (DiagnosticExport, handoffID: UUID)
    {
        guard approveExport else { throw failure(.userRejected) }
        let protection = ExportProtection(owner: .diagnostics, purpose: .diagnosticsExport, recipientID: Self.uuid(80),
                                         destination: .documentPicker, format: .diagnosticsArchive, mode: .sanitized,
                                         explicitConsent: true, requiresPassphrase: false, passphrase: nil)
        return (try DiagnosticExport(operation: read.operation, context: read.context, revision: revision,
                                     categories: categories, maximumEntries: 100, maximumBytes: 4_096,
                                     protection: protection, deadline: read.deadline), Self.uuid(81))
    }

    func export(_ request: DiagnosticExport) async throws -> ExportLease {
        exportRequests.append(request)
        if let exportGate { await exportGate.hold() }
        return try ExportLease(id: Self.uuid(82), stagedOutputID: Self.uuid(83), rootID: root,
                               handoffID: Self.uuid(foreignHandoff ? 99 : 81), owner: .diagnostics,
                               protection: request.protection, operation: request.operation, scope: scope,
                               generations: generations, deadline: request.deadline, issuedAt: clock.now())
    }

    private func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }

    private func artifact(_ value: UInt8) throws -> ArtifactRef {
        try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: digest(value)), kind: ArtifactKindID(rawValue: "ipa")),
                        byteCount: 42, storageReferenceID: Self.uuid(90))
    }

    func inspect(_ artifact: ArtifactRef, policy: ArchivePolicy) async throws -> BundleManifest {
        let hash = try digest(9)
        let bundleID = OriginalBundleID(rawValue: "com.example.bystore.fixture")
        let resource = try ManifestResource(path: BundleRelativePath(rawValue: "Fixture.app/\(Self.privateMarker)"),
                                            digest: hash, byteCount: 10)
        let target = try ManifestTarget(path: BundleRelativePath(rawValue: "Fixture.app"), kind: .mainApplication,
                                        originalBundleID: bundleID, executablePath: BundleRelativePath(rawValue: "Fixture.app/Fixture"),
                                        executableDigest: hash, infoPlistDigest: hash, resources: [resource], byteCount: 42)
        let id = try returnForeignManifest ? self.artifact(10).id : artifact.id
        return try BundleManifest(id: ManifestID(digest: hash), artifactID: id, revision: 1,
                                  originalMainBundleID: bundleID, targets: [target],
                                  platform: ReleasePlatformID(rawValue: "ios"), expandedByteCount: 60)
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let reconcile = certainty == .unknown || certainty == .partial
        return Failure(classification: FailureClassification(domain: .persistence, code: code, phase: .observing,
            retry: reconcile ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: reconcile ? .reconcileEffect : .none), scope: scope)
    }

    private func effect(for operation: OperationIdentity, context: FrozenContext, id: EffectID,
                        certainty: EffectCertainty = .confirmed) -> EffectReceipt {
        EffectReceipt(operationID: operation.operationID, effectID: id, scope: context.scope, generations: context.generations,
                      subjectIDs: [], recordedAt: wallTime, certainty: certainty,
                      evidence: RedactedEvidence(level: .independentlyObserved))
    }

    nonisolated static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot { throw failure(.unavailable) }
    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        throw failure(.unavailable)
    }
    func cancel(_ id: OperationID) async throws -> CancelDisposition { throw failure(.unavailable) }
    func reconcile(_ id: OperationID) async throws -> RecoveryPlan { throw failure(.unavailable) }
    func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle {
        throw failure(.unavailable)
    }
    func acquire(_ input: AcquisitionSpec, policy: AcquisitionPolicy) async throws -> ArtifactLease { throw failure(.unavailable) }
    func stage(_ artifact: ArtifactRef, operation: OperationID) async throws -> StageLease { throw failure(.unavailable) }
    func customize(_ plan: CustomizationPlan, stage: StageLease) async throws -> PreparedBundle { throw failure(.unavailable) }
    func sign(_ plan: SigningPlan, stage: StageLease, identity: SigningLease) async throws -> SigningArtifact {
        throw failure(.unavailable)
    }
    func verify(_ artifact: ArtifactRef, policy: VerificationPolicy) async throws -> VerificationReport { throw failure(.unavailable) }
    func package(_ signed: SigningArtifact, format: PackageFormat) async throws -> ArtifactLease { throw failure(.unavailable) }
    func release(_ lease: ArtifactLease) async {}
    func collect(_ request: CollectionRequest) async throws -> CollectionReport { throw failure(.unavailable) }
}
