import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0011Tests: XCTestCase {
    func testEveryCanonicalStepRequiresBothItsOwnSettingAndTheMasterSwitch() throws {
        let defaults = try configuration()
        let masterOnly = try configuration(["SET-053"])
        let registry = try M18Settings.configurationRegistry()
        XCTAssertEqual(M18OperationLoggingStep.allCases.count, 40)
        for (index, step) in M18OperationLoggingStep.allCases.enumerated() {
            let setting = "SET-\(139 + index)"
            let alias = "Step_\(step.rawValue)"
            XCTAssertEqual(registry.resolve(alias)?.id.rawValue, setting)
            let source = LoggingAndRotation.Source.operation(step)
            XCTAssertFalse(source.allowsVerboseLogging(using: defaults))
            XCTAssertFalse(source.allowsVerboseLogging(using: masterOnly))
            XCTAssertFalse(try source.allowsVerboseLogging(using: configuration([setting])))

            let enabled = try configuration(["SET-053", setting])
            let recorded = M18OperationLoggingStep.allCases.filter {
                LoggingAndRotation.Source.operation($0).allowsVerboseLogging(using: enabled)
            }
            XCTAssertEqual(recorded, [step])
        }
    }

    func testBothPreflightsUseOneLegacyAliasAndOneBooleanSetting() throws {
        let scope = try globalScope()
        let historical = try M18LegacySettingEntry(key: "Step_preflightChecks", value: SettingValue(boolean: true))
        let master = try M18LegacySettingEntry(key: "isVerboseOperationsLoggingEnabled", value: SettingValue(boolean: true))
        let migrated = try M18Settings.migrateConfiguration([historical, master],
            sourceSchema: .unversionedUserDefaults, globalScope: scope)
        XCTAssertEqual(migrated.settings.map(\.identity.id.rawValue).sorted(), ["SET-053", "SET-151"])
        XCTAssertTrue(migrated.unconsumedLegacyEntries.isEmpty)

        let enabled = try configuration(scope: scope, settings: migrated.settings)
        let paths: [LoggingAndRotation.Source] = [.pipelinePreflight, .standalonePreflight]
        for path in paths {
            XCTAssertTrue(path.allowsVerboseLogging(using: enabled))
            XCTAssertFalse(try path.allowsVerboseLogging(using: configuration(["SET-053"])))
        }
        XCTAssertThrowsError(try M18Settings.migrateConfiguration(
            [historical, try M18LegacySettingEntry(key: "SET-151", value: SettingValue(boolean: false))],
            sourceSchema: .unversionedUserDefaults, globalScope: scope
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
    }

    func testUnknownDiagnosticBucketDoesNotActivateAnUnrecognizedLegacyEntry() throws {
        let scope = try globalScope()
        let opaque = try M18LegacySettingEntry(key: "Step_OpaqueFixture", value: SettingValue(boolean: true))
        let master = try M18LegacySettingEntry(key: "SET-053", value: SettingValue(boolean: true))
        let migrated = try M18Settings.migrateConfiguration([opaque, master],
            sourceSchema: .unversionedUserDefaults, globalScope: scope)
        XCTAssertEqual(migrated.unconsumedLegacyEntries, [opaque])
        let opaqueOnly = try configuration(scope: scope, settings: migrated.settings)
        let diagnostic = LoggingAndRotation.Source.operation(.unknown)
        XCTAssertFalse(diagnostic.allowsVerboseLogging(using: opaqueOnly))

        let enabled = try configuration(["SET-053", "SET-178"])
        XCTAssertTrue(diagnostic.allowsVerboseLogging(using: enabled))
        XCTAssertFalse(LoggingAndRotation.Source.operation(.installApp).allowsVerboseLogging(using: enabled))
    }

    func testWidgetVerbosityIsIndependentOfTheOperationMasterAndDeveloperVisibility() throws {
        let widget = LoggingAndRotation.Source.widget
        let operation = LoggingAndRotation.Source.operation(.installApp)
        let defaults = try configuration()
        let widgetOnly = try configuration(["SET-099"])
        let operationOnly = try configuration(["SET-053", "SET-071", "SET-146"])
        XCTAssertFalse(widget.allowsVerboseLogging(using: defaults))
        XCTAssertTrue(widget.allowsVerboseLogging(using: widgetOnly))
        XCTAssertFalse(operation.allowsVerboseLogging(using: widgetOnly))
        XCTAssertFalse(widget.allowsVerboseLogging(using: operationOnly))
        XCTAssertTrue(operation.allowsVerboseLogging(using: operationOnly))
    }

    func testFilteredVerboseEventsDoNotCallTheSinkAndOrdinaryEventsKeepTheirPath() async throws {
        let sink = FailingDiagnosticSink()
        let logging = LoggingAndRotation(sink: sink)
        let defaults = try configuration()
        let event = try request(scope: defaults.scope)
        let filtered = try await logging.apply(event, configuration: defaults, source: .pipelinePreflight, verbose: true)
        XCTAssertNil(filtered)
        let before = await sink.operationIDs
        XCTAssertTrue(before.isEmpty)

        let widget = try configuration(["SET-099"])
        let widgetEvent = try request(scope: widget.scope)
        for (source, verbose, settings, request) in [
            (LoggingAndRotation.Source.pipelinePreflight, false, defaults, event),
            (.widget, true, widget, widgetEvent)
        ] {
            do {
                _ = try await logging.apply(request, configuration: settings, source: source, verbose: verbose)
                XCTFail("An admitted attempt must return the sink's failure.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .persistenceFailure)
            }
        }
        let after = await sink.operationIDs
        XCTAssertEqual(after, [event.operation.operationID, widgetEvent.operation.operationID])
    }

    func testStaleAndCancelledVerboseRequestsDoNotReachTheSinkOrDiscloseIdentity() async throws {
        let sink = FailingDiagnosticSink()
        let logging = LoggingAndRotation(sink: sink)
        let allowed = try configuration(["SET-053", "SET-151"])
        let stale = try request(scope: allowed.scope, revision: 6)
        do {
            _ = try await logging.apply(stale, configuration: allowed, source: .standalonePreflight, verbose: true)
            XCTFail("A stale frozen revision must fail before logging.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(failure.operationID, stale.operation.operationID)
            XCTAssertFalse(String(reflecting: failure).contains(stale.operation.operationID.rawValue.uuidString))
        }
        let current = try request(scope: allowed.scope)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await logging.apply(current, configuration: allowed, source: .standalonePreflight, verbose: true)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled request must fail before logging.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .cancelled)
        }
        let attempts = await sink.operationIDs
        XCTAssertTrue(attempts.isEmpty)
    }

    private func globalScope() throws -> SettingScope {
        try SettingScope(installationID: InstallationID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))))
    }

    private func configuration(_ enabled: [String] = []) throws -> M18GlobalConfiguration {
        let scope = try globalScope()
        let settings = try enabled.map { key in
            ConfigurationSetting(identity: SettingIdentity(id: try SettingID(key), scope: scope),
                value: SettingValue(boolean: true), businessOwner: .diagnostics)
        }
        return try configuration(scope: scope, settings: settings)
    }

    private func configuration(scope: SettingScope, settings: [ConfigurationSetting]) throws -> M18GlobalConfiguration {
        let id = ConfigSnapshotID(scope: scope.identity, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 7))
        let snapshot = try ConfigSnapshot(id: id, scope: scope, settings: settings)
        let schema = try M18Settings.configurationSchema()
        XCTAssertTrue(schema.validateSnapshot(snapshot).isEmpty)
        return try M18GlobalConfiguration(snapshot: snapshot, expectedScope: scope, expectedRevision: id.revision)
    }

    private func request(scope: SettingScope, revision: UInt64 = 7) throws -> DiagnosticLogRequest {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let context = try FrozenContext(operationID: operation.operationID, scope: scope.identity,
            configurationRevision: .init(rawValue: revision), generations: .init(),
            deadline: .init(instant: now.addingTimeInterval(30)), interactionPolicy: .foreground)
        let event = try SanitizedEvent(category: .operation, code: .init(rawValue: 3), correlation: operation, occurredAt: now)
        return try DiagnosticLogRequest(change: .append(event), context: context, operation: operation, batchID: UUID(),
            deadline: .init(instant: .init(uptimeNanoseconds: 300)))
    }
}

private actor FailingDiagnosticSink: DiagnosticLogPort {
    private(set) var operationIDs: [OperationID] = []

    func write(_ request: DiagnosticLogRequest) async throws -> CommitReceipt? {
        operationIDs.append(request.operation.operationID)
        throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .committing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
