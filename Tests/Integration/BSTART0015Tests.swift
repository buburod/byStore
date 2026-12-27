import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTART0015Tests: XCTestCase {
    func testRemoveAllProducesOnlyExactOuterRootsAndKeepsMain() async throws {
        let fixture = try ExtensionFixture()
        let policy = try await fixture.policy(.removeAll)
        let result = try fixture.resolve(policy)
        let graph = try fixture.graph(result.customization)
        XCTAssertEqual(graph.removalRoots, [fixture.parent.path, fixture.otherWidget.path])
        XCTAssertEqual(graph.retainedTargets, [fixture.main])
        XCTAssertEqual(result.provisioningTargets, [fixture.main.path])
        XCTAssertEqual(result.profileStrategy, .individualProfiles)
        let candidate = try fixture.candidate([fixture.main], expanded: 100)
        let recorded = try graph.confirm(candidate: candidate, stage: fixture.stage, context: fixture.context,
            revision: 2, at: fixture.now)
        XCTAssertEqual(recorded.outputManifest, candidate)
        XCTAssertEqual(recorded.sourceArtifactID, fixture.source.artifactID)
    }

    func testKeepAllAndExplicitMainProfileRequestRetainEveryTarget() async throws {
        let fixture = try ExtensionFixture()
        let keep = try fixture.resolve(await fixture.policy(.keepAll))
        let shared = try fixture.resolve(await fixture.policy(.useMainProfile))
        XCTAssertEqual(keep.profileStrategy, .individualProfiles)
        XCTAssertEqual(shared.profileStrategy, .requestCompatibleMainProfile)
        for result in [keep, shared] {
            XCTAssertTrue(result.customization.changes.isEmpty)
            XCTAssertEqual(result.provisioningTargets, fixture.source.targets.filter { $0.kind != .nestedCode }.map(\.path))
            XCTAssertEqual(try fixture.graph(result.customization).retainedTargets, fixture.source.targets)
        }
    }

    func testPromptAnswersBindToTheirExactAttemptAndAreNotReplayed() async throws {
        let fixture = try ExtensionFixture()
        let policy = try await fixture.policy(.promptUser)
        let request = try XCTUnwrap(policy.decision)
        assertFailure(.unavailable, fixture) { _ = try fixture.resolve(policy) }
        let remove = fixture.answer(.reject, to: request)
        let keep = fixture.answer(.continueOperation, to: request)
        let reuse = fixture.answer(.chooseSupportedAlternative, to: request)
        let cancel = fixture.answer(.cancelOperation, to: request)
        XCTAssertEqual(try fixture.resolve(policy, answer: remove).provisioningTargets, [fixture.main.path])
        XCTAssertEqual(try fixture.resolve(policy, answer: keep).profileStrategy, .individualProfiles)
        XCTAssertEqual(try fixture.resolve(policy, answer: reuse).profileStrategy, .requestCompatibleMainProfile)
        assertFailure(.cancelled, fixture) { _ = try fixture.resolve(policy, answer: cancel) }
        assertFailure(.staleGeneration, fixture) { _ = try fixture.resolve(policy, answer: remove, consumed: [request.id]) }
        let otherPolicy = try await fixture.policy(.promptUser)
        assertFailure(.staleGeneration, fixture) { _ = try fixture.resolve(otherPolicy, answer: remove) }
    }

    func testNoExtensionsNeedNeitherPromptNorMainProfileReuse() async throws {
        let fixture = try ExtensionFixture(hasExtensions: false)
        for preference in [M08AppExtensionCustomization.promptUser, .removeAll, .keepAll, .useMainProfile] {
            let policy = try await fixture.policy(preference)
            XCTAssertNil(policy.decision)
            let result = try fixture.resolve(policy)
            XCTAssertTrue(result.customization.changes.isEmpty)
            XCTAssertEqual(result.provisioningTargets, [fixture.main.path])
            XCTAssertEqual(result.profileStrategy, .individualProfiles)
        }
    }

    func testNestedRemovalDoesNotSelectAnotherExtensionWithTheSameBasename() throws {
        let fixture = try ExtensionFixture()
        let target = fixture.parent.path
        let overlapping = fixture.nestedWidget.path
        let plan = try CustomizationPlan(operation: fixture.stage.operation, manifest: fixture.source, revision: 1,
            digest: .init(digest: fixture.source.id.digest), changes: [.removeExtension(target), .removeExtension(overlapping)])
        let graph = try fixture.graph(plan)
        XCTAssertEqual(graph.removalRoots, [target])
        XCTAssertEqual(graph.retainedTargets, [fixture.main, fixture.otherWidget])
        XCTAssertEqual(fixture.nestedWidget.path.rawValue.split(separator: "/").last,
                       fixture.otherWidget.path.rawValue.split(separator: "/").last)
    }

    func testOmittedOrChangedRetainedExecutableStopsPreparation() async throws {
        let fixture = try ExtensionFixture()
        let policy = try await fixture.policy(.keepAll)
        let result = try fixture.resolve(policy)
        var wrong = fixture.executables
        wrong.removeValue(forKey: fixture.nestedWidget.executablePath)
        assertFailure(.integrityFailure, fixture) { _ = try fixture.graph(result.customization, executables: wrong) }
        wrong[fixture.nestedWidget.executablePath] = try .init(bytes: Data(repeating: 19, count: 32))
        assertFailure(.integrityFailure, fixture) { _ = try fixture.graph(result.customization, executables: wrong) }
    }

    func testReadbackCannotSubstituteUnrelatedGraphOrPlatform() async throws {
        let fixture = try ExtensionFixture()
        let result = try fixture.resolve(await fixture.policy(.removeAll))
        let graph = try fixture.graph(result.customization)
        let incomplete = try fixture.candidate([fixture.main, fixture.otherWidget], expanded: 200)
        let mismatched = try fixture.candidate([fixture.main], expanded: 100, platform: .init("tvos"))
        for candidate in [incomplete, mismatched] {
            assertFailure(.integrityFailure, fixture) {
                _ = try graph.confirm(candidate: candidate, stage: fixture.stage, context: fixture.context, revision: 2, at: fixture.now)
            }
        }
        XCTAssertEqual(fixture.source.targets.count, 5)
    }

    func testExpiredStageAndWrongConfigurationRevisionFail() async throws {
        let fixture = try ExtensionFixture()
        let policy = try await fixture.policy(.removeAll)
        assertFailure(.deadlineExceeded, fixture) {
            _ = try policy.resolve(stage: fixture.stage, context: fixture.context, revision: 1, at: fixture.stage.deadline.instant)
        }
        let newer = try await fixture.configuration(.removeAll, revision: .init(rawValue: 2))
        assertFailure(.staleGeneration, fixture) {
            _ = try AppExtensionPolicy(stage: fixture.stage, manifest: fixture.source, configuration: newer,
                context: fixture.context, at: fixture.now)
        }
    }

    private func assertFailure(_ expected: FailureCode, _ fixture: ExtensionFixture, _ body: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        do {
            try body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.stage.operation.operationID, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct ExtensionFixture: Sendable {
    let source: BundleManifest
    let stage: StageLease
    let context: FrozenContext
    let main: ManifestTarget
    let parent: ManifestTarget
    let nestedWidget: ManifestTarget
    let otherWidget: ManifestTarget
    let now = MonotonicInstant(uptimeNanoseconds: 10)

    var executables: [BundleRelativePath: SHA256Digest] {
        Dictionary(uniqueKeysWithValues: source.targets.map { ($0.executablePath, $0.executableDigest) })
    }

    init(hasExtensions: Bool = true) throws {
        let scope = try Scope(installationID: .init(UUID()))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: ContextGenerations(), deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground)
        let digest = try SHA256Digest(bytes: Data(repeating: 7, count: 32))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: 400,
            storageReferenceID: UUID())
        func target(_ path: String, kind: ArtifactTargetKind, parent: BundleRelativePath?, id: String?) throws -> ManifestTarget {
            try .init(path: .init(rawValue: path), kind: kind, parentPath: parent, originalBundleID: id.map { .init($0) },
                executablePath: .init(rawValue: path + "/Code"), executableDigest: digest, infoPlistDigest: digest, byteCount: 100)
        }
        main = try target("Payload/Demo.app", kind: .mainApplication, parent: nil, id: "org.example.private-sentinel")
        parent = try target(main.path.rawValue + "/PlugIns/Parent.appex", kind: .appExtension,
            parent: main.path, id: "org.example.parent")
        nestedWidget = try target(parent.path.rawValue + "/PlugIns/Widget.appex", kind: .appExtension,
            parent: parent.path, id: "org.example.nested")
        otherWidget = try target(main.path.rawValue + "/PlugIns/Widget.appex", kind: .appExtension,
            parent: main.path, id: "org.example.independent")
        let nestedCode = try target(nestedWidget.path.rawValue + "/Frameworks/Child.framework", kind: .nestedCode,
            parent: nestedWidget.path, id: nil)
        let selected = hasExtensions ? [main, parent, nestedWidget, otherWidget, nestedCode] : [main]
        source = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
            originalMainBundleID: .init("org.example.private-sentinel"), targets: selected, platform: .init("ios"),
            expandedByteCount: UInt64(selected.count * 100))
        stage = try StageLease(id: UUID(), source: artifact, manifest: source, operation: operation, context: context,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)), stageRevision: 1, issuedAt: now)
    }

    func configuration(_ mode: M08AppExtensionCustomization, revision: ConfigurationRevision = .init(rawValue: 1))
        async throws -> M08FrozenJobConfiguration {
        let scope = try SettingScope(identity: context.scope)
        let entry = ConfigurationSetting(identity: .init(id: try SettingID("SET-048"), scope: scope),
            value: try SettingValue(string: mode.rawValue), businessOwner: .artifacts)
        let snapshot = try ConfigSnapshot(id: .init(scope: context.scope, schemaVersion: 1, revision: revision),
            scope: scope, settings: [entry])
        return try await .init(configuration: M08Settings.loadGlobalConfiguration(from: ExtensionConfigFixture(value: snapshot),
            expectedScope: scope, expectedRevision: revision))
    }

    func policy(_ mode: M08AppExtensionCustomization) async throws -> AppExtensionPolicy {
        try await AppExtensionPolicy(stage: stage, manifest: source, configuration: configuration(mode), context: context, at: now)
    }

    func resolve(_ policy: AppExtensionPolicy, answer: DecisionAnswer? = nil, consumed: Set<DecisionID> = []) throws -> AppExtensionResolution {
        try policy.resolve(stage: stage, context: context, answer: answer, consumed: consumed, revision: 1, at: now)
    }

    func answer(_ choice: DecisionChoice, to request: DecisionRequest) -> DecisionAnswer {
        .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
              generations: request.generations, choice: choice)
    }

    func graph(_ plan: CustomizationPlan, executables: [BundleRelativePath: SHA256Digest]? = nil) throws -> ExtensionGraphCustomization {
        try ExtensionGraphCustomizer.prepare(plan: plan, source: source, stage: stage, context: context,
            executables: executables ?? self.executables, at: now)
    }

    func candidate(_ targets: [ManifestTarget], expanded: UInt64,
                   platform: ReleasePlatformID = .init("ios")) throws -> BundleManifest {
        let digest = try SHA256Digest(bytes: Data(repeating: 8, count: 32))
        return try BundleManifest(id: .init(digest: digest), artifactID: .init(digest: .init(digest: digest), kind: .init("ipa")),
            revision: 1, originalMainBundleID: source.originalMainBundleID, targets: targets, platform: platform,
            expandedByteCount: expanded)
    }
}

private struct ExtensionConfigFixture: ConfigurationPort {
    let value: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}
