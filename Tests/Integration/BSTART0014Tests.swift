import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTART0014Tests: XCTestCase {
    func testSavedMainAndExtensionPlistsProduceExactScopedReplacements() throws {
        let fixture = try PlistFixture()
        let main = try fixture.override(fixture.main, values: ["CFBundleDisplayName": .string("private-sentinel main"),
            "UserNumber": .integer(17), "UserDate": .date(Date(timeIntervalSinceReferenceDate: 1.25))])
        let ext = try fixture.override(fixture.widget, values: ["UserFlag": .boolean(true)])
        let saved = try fixture.saved([main, ext])
        let plan = try fixture.plan(saved: saved)
        let replacements = try fixture.replace(plan)
        XCTAssertEqual(replacements.count, 2)
        for replacement in replacements {
            let values = try XCTUnwrap(try PropertyListSerialization.propertyList(from: replacement.data, format: nil) as? [String: Any])
            let original = try XCTUnwrap(fixture.plists[replacement.path])
            XCTAssertEqual(replacement.originalDigest, try plistDigest(original))
            XCTAssertEqual(replacement.newDigest, try plistDigest(replacement.data))
            XCTAssertEqual(values["Unrelated"] as? String, "private-sentinel original")
            if replacement.path == fixture.mainPlist {
                XCTAssertEqual(values["CFBundleIdentifier"] as? String, fixture.mainID.rawValue)
                XCTAssertEqual(values["CFBundleDisplayName"] as? String, "private-sentinel main")
                XCTAssertEqual(values["UserNumber"] as? Int, 17)
                XCTAssertEqual(values["UserDate"] as? Date, Date(timeIntervalSinceReferenceDate: 1.25))
            } else {
                XCTAssertEqual(values["CFBundleIdentifier"] as? String, fixture.widgetID.rawValue)
                XCTAssertEqual(values["UserFlag"] as? Bool, true)
            }
            XCTAssertFalse(String(reflecting: replacement).contains("private-sentinel"))
        }
        XCTAssertEqual(saved.propertyListOverrides?.count, 2)
        XCTAssertNil(saved.alternateIcon.protectedPNG)
    }

    func testExplicitEmptySelectionAndRetainedRemovedTargetsAreInert() throws {
        let fixture = try PlistFixture()
        let entry = try fixture.override(fixture.main, values: ["UserFlag": .boolean(true)])
        let removed = try M08PropertyListOverride(bundleIdentifier: .init("org.example.retired-extension"),
            values: ["UserFlag": .boolean(true)])
        let saved = try fixture.saved([entry, removed])
        XCTAssertEqual(try fixture.plan(saved: saved).changes.count, 1)
        XCTAssertEqual(saved.propertyListOverrides?.count, 2)
        XCTAssertTrue(try fixture.plan(saved: saved, edited: []).changes.isEmpty)
        assertFailure(.invalidInput) { _ = try fixture.plan(edited: [removed]) }
    }

    func testEditorPresentationUsesM01SnapshotAndSkipsStoreUpdatePrompt() async throws {
        let fixture = try PlistFixture()
        let disabled = try await fixture.settings(customize: false)
        let sheet = try await fixture.settings(customize: true)
        let dialog = try await fixture.settings(customize: true, sheet: false)
        let absent = try await InfoPlistCustomization.editorPresentation(configuration: disabled.config, context: fixture.context,
            isStoreUpdate: false, from: disabled.port)
        let update = try await InfoPlistCustomization.editorPresentation(configuration: sheet.config, context: fixture.context,
            isStoreUpdate: true, from: sheet.port)
        let asSheet = try await InfoPlistCustomization.editorPresentation(configuration: sheet.config, context: fixture.context,
            isStoreUpdate: false, from: sheet.port)
        let asDialog = try await InfoPlistCustomization.editorPresentation(configuration: dialog.config, context: fixture.context,
            isStoreUpdate: false, from: dialog.port)
        XCTAssertNil(absent)
        XCTAssertNil(update)
        XCTAssertEqual(asSheet, .sheet)
        XCTAssertEqual(asDialog, .dialog)
    }

    func testReservedSigningAndExecutableFieldsFailBeforePreparation() throws {
        let fixture = try PlistFixture()
        for key in ["CFBundleIdentifier", "cfbundleidentifier", "CFBundleExecutable", "application-identifier",
                    "com.apple.developer.team-identifier", "com.apple.security.app-sandbox"] {
            let entry = try fixture.override(fixture.main, values: [key: .string("private-sentinel replacement")])
            assertFailure(.invalidInput) { _ = try fixture.plan(edited: [entry]) }
        }
        let mutable = try fixture.override(fixture.main, values: ["CFBundleDisplayName": .string("private-sentinel approved")])
        XCTAssertEqual(try fixture.plan(edited: [mutable]).changes.count, 1)
    }

    func testMalformedOriginalAndUnsupportedTypedValueNeverProduceReplacement() throws {
        let fixture = try PlistFixture(malformedMain: true)
        let override = try fixture.override(fixture.main, values: ["UserFlag": .boolean(true)])
        let plan = try fixture.plan(edited: [override])
        assertFailure(.invalidInput) { _ = try fixture.replace(plan) }
        assertFailure(.invalidInput) {
            _ = try fixture.override(fixture.main, values: ["UserNumber": .real(.nan)])
        }
    }

    func testStaleScopeAndStalePlistCannotChangeAnyTarget() throws {
        let fixture = try PlistFixture()
        let other = try PlistFixture()
        let main = try fixture.override(fixture.main, values: ["UserNumber": .integer(8)])
        let ext = try fixture.override(fixture.widget, values: ["UserFlag": .boolean(true)])
        let foreign = try other.saved([main])
        assertFailure(.staleGeneration) { _ = try fixture.plan(saved: foreign) }
        let plan = try fixture.plan(edited: [main, ext])
        var altered = fixture.plists
        altered[fixture.widgetPlist] = Data("private-sentinel stale bytes".utf8)
        assertFailure(.integrityFailure) { _ = try fixture.replace(plan, plists: altered) }
        XCTAssertEqual(try fixture.replace(plan).count, 2)
    }

    func testPlanRejectsConflictingRemovalAndDisplayNameEdits() throws {
        let fixture = try PlistFixture()
        let override = try fixture.override(fixture.widget, values: ["CFBundleDisplayName": .string("Widget")])
        let plan = try fixture.plan(edited: [override])
        for conflict in [CustomizationChange.removeExtension(fixture.widget), .setDisplayName(target: fixture.widget, value: "Other")] {
            assertFailure(.invalidInput) {
                _ = try CustomizationPlan(operation: plan.operation, manifest: fixture.manifest, revision: plan.revision,
                    digest: plan.digest, changes: plan.changes + [conflict])
            }
        }
    }

    func testIndependentKeyOrderAndTargetOrderHaveTheSamePlanDigest() throws {
        let fixture = try PlistFixture()
        let keys = [("Z", M08PropertyListValue.integer(1)), ("A", .real(1.0)), ("D", .boolean(true))]
        let first = try fixture.override(fixture.main, values: Dictionary(uniqueKeysWithValues: keys))
        let reversed = try fixture.override(fixture.main, values: Dictionary(uniqueKeysWithValues: keys.reversed()))
        let ext = try fixture.override(fixture.widget, values: ["Other": .boolean(false)])
        let originalPlan = try fixture.plan(edited: [first, ext])
        let reorderedPlan = try fixture.plan(edited: [ext, reversed])
        XCTAssertEqual(originalPlan, reorderedPlan)
        XCTAssertEqual(try fixture.replace(originalPlan).map(\.newDigest), try fixture.replace(reorderedPlan).map(\.newDigest))
        let changed = try fixture.override(fixture.main, values: ["Z": .integer(2), "A": .real(1.0), "D": .boolean(true)])
        XCTAssertNotEqual(originalPlan.digest, try fixture.plan(edited: [changed, ext]).digest)
    }

    func testRepeatedReplacementPreservesNestedTypedValuesAndExactBytes() throws {
        let fixture = try PlistFixture()
        let nested = Dictionary(uniqueKeysWithValues: (0..<64).map {
            ("PrivateKey\($0)", M08PropertyListValue.integer(Int64($0)))
        })
        let date = Date(timeIntervalSinceReferenceDate: 1.25)
        let override = try fixture.override(fixture.main, values: [
            "UserNested": .dictionary(nested), "UserDate": .date(date),
            "UserArray": .array([.boolean(true), .integer(1), .real(1), .data(Data([0, 130, 255]))])
        ])
        let plan = try fixture.plan(edited: [override])
        let first = try XCTUnwrap(fixture.replace(plan).first)
        let repeated = try (0..<64).map { _ in try XCTUnwrap(fixture.replace(plan).first).data }
        XCTAssertEqual(Set(repeated), [first.data])
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: first.data,
            format: nil) as? [String: Any])
        XCTAssertEqual(plist["UserNested"] as? [String: Int64], nested.mapValues {
            if case .integer(let value) = $0 { return value }
            return -1
        })
        XCTAssertEqual(plist["UserDate"] as? Date, date)
        let array = try XCTUnwrap(plist["UserArray"] as? [Any])
        XCTAssertEqual(array[0] as? Bool, true)
        XCTAssertEqual(array[1] as? Int, 1)
        XCTAssertEqual(array[2] as? Double, 1)
        XCTAssertEqual(array[3] as? Data, Data([0, 130, 255]))
    }

    func testExpiredStageRefusesPreparationAndReplacement() throws {
        let fixture = try PlistFixture()
        let front = try fixture.override(fixture.main, values: ["Flag": .boolean(false)])
        let expired = fixture.stage.deadline.instant
        let live = try fixture.plan(edited: [front])
        assertFailure(.deadlineExceeded) { _ = try fixture.plan(edited: [front], at: expired) }
        assertFailure(.deadlineExceeded) {
            _ = try BundlePlistCustomizer.replacements(plan: live, stage: fixture.stage, manifest: fixture.manifest,
                current: fixture.context, plists: fixture.plists, at: expired)
        }
    }

    private func assertFailure(_ expected: FailureCode, _ body: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        do {
            try body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct PlistFixture: Sendable {
    let main = try! BundleRelativePath(rawValue: "Payload/Demo.app")
    let widget = try! BundleRelativePath(rawValue: "Payload/Demo.app/PlugIns/Widget.appex")
    let mainPlist = try! BundleRelativePath(rawValue: "Payload/Demo.app/Info.plist")
    let widgetPlist = try! BundleRelativePath(rawValue: "Payload/Demo.app/PlugIns/Widget.appex/Info.plist")
    let mainID = OriginalBundleID("org.example.private-sentinel.demo")
    let widgetID = OriginalBundleID("org.example.private-sentinel.widget")
    let context: FrozenContext
    let manifest: BundleManifest
    let stage: StageLease
    let plists: [BundleRelativePath: Data]

    init(malformedMain: Bool = false) throws {
        let installation = InstallationID(UUID())
        let sourceID = SourceID(UUID())
        let scope = try Scope(installationID: installation,
            appID: .catalog(.init(sourceID: sourceID, originalBundleID: mainID)), sourceID: sourceID)
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: ContextGenerations(), deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground)
        func bytes(_ id: OriginalBundleID, binary: String) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id.rawValue, "CFBundleExecutable": binary,
                "Unrelated": "private-sentinel original"], format: .binary, options: 0)
        }
        let app = malformedMain ? Data([1, 2, 3]) : try bytes(mainID, binary: "Demo")
        let extensionBytes = try bytes(widgetID, binary: "Widget")
        plists = [mainPlist: app, widgetPlist: extensionBytes]
        let digest = try plistDigest(Data([3, 5, 7]))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
            byteCount: 500, storageReferenceID: UUID())
        let targets = try [
            ManifestTarget(path: main, kind: .mainApplication, originalBundleID: mainID,
                executablePath: .init(rawValue: main.rawValue + "/Demo"), executableDigest: digest,
                infoPlistDigest: plistDigest(app), byteCount: 500),
            ManifestTarget(path: widget, kind: .appExtension, parentPath: main, originalBundleID: widgetID,
                executablePath: .init(rawValue: widget.rawValue + "/Widget"), executableDigest: digest,
                infoPlistDigest: plistDigest(extensionBytes), byteCount: 400)
        ]
        manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: mainID, targets: targets, platform: .init("ios"), expandedByteCount: 900)
        stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: operation, context: context,
            deadline: .init(instant: .init(uptimeNanoseconds: 10_000)), stageRevision: 1, issuedAt: .init(uptimeNanoseconds: 1))
    }

    func settings(customize: Bool, sheet: Bool? = nil) async throws -> (config: M08FrozenJobConfiguration, port: PlistConfigurationFixture) {
        let global = try Scope(installationID: context.scope.installationID)
        let scope = try SettingScope(identity: global)
        var settings = [
            ConfigurationSetting(identity: .init(id: try SettingID("SET-039"), scope: scope),
                value: SettingValue(boolean: customize), businessOwner: .artifacts)
        ]
        if let sheet {
            settings.append(ConfigurationSetting(identity: .init(id: try SettingID("SET-040"), scope: scope),
                value: SettingValue(boolean: sheet), businessOwner: .application))
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: global, schemaVersion: 1, revision: context.configurationRevision),
            scope: scope, settings: settings)
        let port = PlistConfigurationFixture(value: snapshot)
        let config = try await M08Settings.loadGlobalConfiguration(from: port, expectedScope: scope,
            expectedRevision: context.configurationRevision)
        return (.init(configuration: config), port)
    }

    func override(_ target: BundleRelativePath, values: [String: M08PropertyListValue]) throws -> M08PropertyListOverride {
        try .init(bundleIdentifier: target == main ? mainID : widgetID, values: values)
    }

    func saved(_ overrides: [M08PropertyListOverride]) throws -> M08ApplicationConfiguration {
        try .init(scope: SettingScope(identity: context.scope), revision: .init(rawValue: 5), propertyListOverrides: overrides)
    }

    func plan(saved: M08ApplicationConfiguration? = nil, edited: [M08PropertyListOverride]? = nil,
              at now: MonotonicInstant = .init(uptimeNanoseconds: 10)) throws -> CustomizationPlan {
        try InfoPlistCustomization.plan(stage: stage, manifest: manifest, context: context,
            saved: saved, edited: edited, revision: 2, at: now)
    }

    func replace(_ plan: CustomizationPlan, plists: [BundleRelativePath: Data]? = nil) throws -> [BundlePlistCustomizer.Replacement] {
        try BundlePlistCustomizer.replacements(plan: plan, stage: stage, manifest: manifest, current: context,
            plists: plists ?? self.plists, at: .init(uptimeNanoseconds: 10))
    }
}

private func plistDigest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
    try .init(bytes: Data(SHA256.hash(data: data)))
}

private struct PlistConfigurationFixture: ConfigurationPort {
    let value: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}
