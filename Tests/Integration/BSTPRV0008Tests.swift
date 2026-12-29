import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTPRV0008Tests: XCTestCase {
    func testChoicePlansMainExtensionBackgroundAndDiscoveryTogether() async throws {
        let f = try await IdentifierFixture()
        let effective = EffectiveBundleID("com.example.private-fixture.choice.TEAM000001")
        let portal = try f.portalRecord(effective.rawValue)
        let plan = try f.plan(choice: .confirmed(identifier: .init("com.example.private-fixture.choice"), appendTeamID: true),
                              pages: [f.page([portal])])
        let main = try XCTUnwrap(plan.rewrites.first)
        let extensionPlan = try XCTUnwrap(plan.rewrites.last)
        XCTAssertEqual(main.target.effectiveBundleID, effective)
        XCTAssertEqual(extensionPlan.target.effectiveBundleID.rawValue, effective.rawValue + ".share")
        XCTAssertEqual(main.schedulerIdentifiers, [effective.rawValue, effective.rawValue + ".refresh", "com.other.job"])
        XCTAssertEqual(extensionPlan.schedulerIdentifiers, [effective.rawValue + ".share.refresh"])
        XCTAssertEqual(main.reusablePortalID, portal.key)
        XCTAssertNotEqual(main.discoveryTypeIdentifier, extensionPlan.discoveryTypeIdentifier)
        XCTAssertTrue(main.discoveryTypeIdentifier.hasPrefix(f.namespace.rawValue + ".installed."))
        XCTAssertFalse(String(reflecting: plan).contains("private-fixture"))
        XCTAssertEqual(plan.stage, f.stage)
        XCTAssertEqual(plan.applicationRevision, f.frozen.application.revision)
    }

    func testAncestorNewIdentifierRewritesOriginalSchedulerPrefix() async throws {
        let f = try await IdentifierFixture()
        let plan = try f.plan(choice: .confirmed(identifier: .init("com.example"), appendTeamID: false))
        XCTAssertEqual(plan.rewrites.first?.schedulerIdentifiers, ["com.example", "com.example.refresh", "com.other.job"])
        XCTAssertEqual(plan.rewrites.last?.schedulerIdentifiers, ["com.example.share.refresh"])
    }

    func testDefaultsAndSavedOverridesFollowTheFrozenAppendChoice() async throws {
        let fresh = try await IdentifierFixture(prompt: false, append: false)
        XCTAssertEqual(try fresh.plan().targets.first?.effectiveBundleID.rawValue, fresh.manifest.originalMainBundleID.rawValue)
        let base = EffectiveBundleID("com.example.private-fixture.saved")
        let saved = try await IdentifierFixture(prompt: false, saved: base)
        let plan = try saved.plan()
        XCTAssertEqual(plan.targets.first?.effectiveBundleID.rawValue, base.rawValue + ".TEAM000001")
    }

    func testGlobalPromptAndForegroundFenceOnlyTheExplicitChoice() async throws {
        let choice = IdentifierPlanner.Choice.confirmed(identifier: .init("com.example.private-fixture.choice"), appendTeamID: false)
        for f in [try await IdentifierFixture(prompt: false), try await IdentifierFixture(interaction: .backgroundReadOnly)] {
            expect(.userRejected) { _ = try f.plan(choice: choice) }
            XCTAssertNoThrow(try f.plan())
        }
    }

    func testWrongExtensionPrefixAndCaseAliasesFailBeforePlanning() async throws {
        let unrelated = try await IdentifierFixture(extensions: ["com.example.other.share"])
        expect(.invalidInput) { _ = try unrelated.plan() }
        let ambiguous = try await IdentifierFixture(extensions: ["com.example.private-fixture.share", "com.example.private-fixture.Share"])
        expect(.conflictingIdentity) { _ = try ambiguous.plan() }
    }

    func testPortalCaseAliasesAndDuplicateResourcesCannotBeReused() async throws {
        let f = try await IdentifierFixture(append: false)
        let main = f.manifest.originalMainBundleID.rawValue
        let alias = try f.portalRecord(main.uppercased())
        expect(.conflictingIdentity) { _ = try f.plan(pages: [f.page([alias])]) }
        let same = try f.portalRecord(main, key: "second-app-id")
        expect(.conflictingIdentity) { _ = try f.plan(pages: [f.page([alias, same])]) }
    }

    func testOnlyCompleteCoherentPortalPaginationSuppliesCollisionReadback() async throws {
        let f = try await IdentifierFixture(append: false)
        let record = try f.portalRecord(f.manifest.originalMainBundleID.rawValue)
        let first = try f.page([record], limit: 1, more: true)
        let last = try f.page([], offset: 1, limit: 1)
        XCTAssertEqual(try f.plan(pages: [first, last]).rewrites.first?.reusablePortalID, record.key)
        expect(.unavailable) { _ = try f.plan(pages: [first]) }
        expect(.staleGeneration) { _ = try f.plan(pages: [first, f.page([], offset: 1, limit: 1, revision: 2)]) }
    }

    func testRetainedMainExtensionAndSharedGroupKeepExactContainerIdentity() async throws {
        let f = try await IdentifierFixture(update: true)
        let before = try XCTUnwrap(f.installed)
        let plan = try f.plan()
        XCTAssertEqual(plan.targets.first?.effectiveBundleID, before.key.effectiveBundleID)
        XCTAssertEqual(plan.targets.last?.effectiveBundleID, before.extensions.first?.effectiveBundleID)
        XCTAssertEqual(plan.installedRevision, before.revision)
        XCTAssertEqual(plan.targets.map { $0.appGroups.map(\.identifier) }, [[f.group.identifier], [f.group.identifier]])
    }

    func testExplicitContainerChangeAndMissingSharedGroupRequireAnotherPlan() async throws {
        let f = try await IdentifierFixture(update: true)
        expect(.conflictingIdentity) {
            _ = try f.plan(choice: .confirmed(identifier: .init("com.example.private-fixture.replace"), appendTeamID: false))
        }
        expect(.conflictingIdentity) { _ = try f.plan(groups: []) }
        let occupied = try XCTUnwrap(f.installed).key
        XCTAssertNoThrow(try f.plan(occupied: [occupied]))
    }

    func testWrongRevisionMetadataAndForeignOccupiedSlotCannotPublishPlan() async throws {
        let f = try await IdentifierFixture(append: false)
        expect(.staleGeneration) { _ = try f.plan(appRevision: .init(rawValue: 99)) }
        let target = try XCTUnwrap(f.notes.first)
        let mismatched = try IdentifierPlanner.Metadata(target: target.target, infoPlistDigest: IdentifierFixture.digest(99))
        expect(.invalidInput) { _ = try f.plan(metadata: [mismatched] + f.notes.dropFirst()) }
        let occupied = InstalledApplicationKey(deviceID: f.device, effectiveBundleID: .init(f.manifest.originalMainBundleID.rawValue))
        expect(.conflictingIdentity) { _ = try f.plan(occupied: [occupied]) }
    }

    func testDeterministicGraphAndDeclaredDiscoveryConflicts() async throws {
        let f = try await IdentifierFixture()
        let plan = try f.plan()
        XCTAssertEqual(try f.plan(metadata: Array(f.notes.reversed())), plan)
        let main = try XCTUnwrap(f.notes.first)
        let discovery = try XCTUnwrap(plan.rewrites.first?.discoveryTypeIdentifier)
        let claimed = IdentifierPlanner.Metadata(target: main.target, infoPlistDigest: main.infoPlistDigest,
            schedulerIdentifiers: main.schedulerIdentifiers, exportedTypeIdentifiers: [discovery.uppercased()])
        expect(.conflictingIdentity) { _ = try f.plan(metadata: [claimed] + f.notes.dropFirst()) }
    }

    func testCancelledOrExpiredStageHasNoPlan() async throws {
        let f = try await IdentifierFixture()
        expect(.deadlineExceeded) { _ = try f.plan(at: f.stage.deadline.instant) }
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            expect(.cancelled) { _ = try f.plan() }
        }.value
    }

    func testEntitlementsRemainFrozenAndOversizePlistFieldRejects() async throws {
        let f = try await IdentifierFixture()
        let plan = try f.plan()
        XCTAssertEqual(plan.targets.map(\.entitlements), f.notes.map(\.target.entitlements))
        let main = try XCTUnwrap(f.notes.first)
        let invalid = IdentifierPlanner.Metadata(target: main.target, infoPlistDigest: main.infoPlistDigest,
            schedulerIdentifiers: [String(repeating: "a", count: 1_025)])
        expect(.invalidInput) { _ = try f.plan(metadata: [invalid] + f.notes.dropFirst()) }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () throws -> Void) {
        do {
            try call()
            XCTFail("Expected typed planning failure.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-fixture"), file: file, line: line)
        } catch {
            XCTFail("Unexpected planning error.", file: file, line: line)
        }
    }
}

private typealias IdentifierPlanner = BundleIdentifierCustomization

private struct IdentifierFixture: Sendable {
    let frozen: M07FrozenProvisioningConfiguration
    let stage: StageLease
    let manifest: BundleManifest
    let notes: [IdentifierPlanner.Metadata]
    let account: AccountTeamScope
    let team: AccountTeamKey
    let device: DeviceID
    let namespace: PortalBundleIdentifier
    let group: PortalAppGroupDescriptor
    let installed: InstalledApplicationRecord?
    let time = Date(timeIntervalSince1970: 1_800_000_000)

    init(prompt: Bool = true, append: Bool = true, saved: EffectiveBundleID? = nil,
         interaction: InteractionPolicy = .foreground, update: Bool = false,
         extensions: [String] = ["com.example.private-fixture.share"]) async throws {
        let installation = InstallationID(Self.id(1))
        let accountID = AccountID(Self.id(2))
        let teamID = AppleTeamID("TEAM000001")
        let team = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let device = DeviceID(Self.id(3))
        let operation = OperationIdentity(operationID: .init(Self.id(6)), attemptID: .init(Self.id(7)), requestID: .init(Self.id(8)))
        let mainID = OriginalBundleID("com.example.private-fixture")
        let sourceID = SourceID(Self.id(4))
        let installedKey = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("com.example.private-fixture.retained"))
        let app: ApplicationScopeID = update ? .installed(installedKey)
            : .catalog(.init(sourceID: sourceID, originalBundleID: mainID))
        let scope = try Scope(installationID: installation, accountID: accountID, teamID: teamID, deviceID: device,
                              appID: app, sourceID: update ? nil : sourceID)
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 2),
                                             team: .init(rawValue: 3), device: .init(rawValue: 4))
        account = try .init(installationID: installation, accountID: accountID, accountGeneration: .init(rawValue: 1),
                            sessionGeneration: .init(rawValue: 2), teamID: teamID, teamGeneration: .init(rawValue: 3))
        let context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 5),
            generations: generations, deadline: .init(instant: time.addingTimeInterval(60)), interactionPolicy: interaction)
        let settingsScope = try SettingScope(identity: scope)
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let row = try ConfigurationSetting(identity: .init(id: SettingID(M07Settings.set043), scope: globalScope),
            value: SettingValue(boolean: prompt), businessOwner: .provisioning)
        let snapshot = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1,
            revision: context.configurationRevision), scope: globalScope, settings: [row])
        let global = try await M07Settings.loadGlobalConfiguration(from: IdentifierConfiguration(snapshot),
            expectedScope: globalScope, expectedRevision: context.configurationRevision)
        frozen = try .init(global: global, application: .init(scope: settingsScope, revision: .init(rawValue: 7),
            customBundleIdentifier: saved), session: .init(appendTeamID: append, context: context),
            context: context, expectedApplicationScope: settingsScope)
        let mainPath = try BundleRelativePath(rawValue: "Payload/Demo.app")
        let main = try Self.target(path: mainPath, id: mainID, sequence: 10)
        let children = try extensions.enumerated().map { index, identifier in
            try Self.target(path: BundleRelativePath(rawValue: mainPath.rawValue + "/PlugIns/Ext\(index).appex"),
                        id: OriginalBundleID(identifier), parent: mainPath, sequence: UInt8(11 + index))
        }
        let id = try ManifestID(digest: Self.digest(20))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: Self.digest(19)), kind: .init("ipa")),
            byteCount: 128, manifestID: id, storageReferenceID: Self.id(21))
        let manifest = try BundleManifest(id: id, artifactID: artifact.id, revision: 1, originalMainBundleID: mainID,
            targets: [main] + children, platform: .init("ios"), expandedByteCount: 32)
        self.manifest = manifest
        stage = try .init(id: Self.id(22), source: artifact, manifest: manifest, operation: operation, context: context,
            deadline: .init(instant: .init(uptimeNanoseconds: 50)), stageRevision: 1, issuedAt: .init(uptimeNanoseconds: 1))
        let group = try PortalAppGroupDescriptor(key: .init(accountTeam: team, kind: .appGroup, resourceID: "existing-group"),
            identifier: .init(rawValue: "group.com.example.private-fixture"), displayName: .init(rawValue: "Fixture"), version: .unversioned)
        let authorized = try ProvisioningGroupAuthorization(accountTeam: team, identifier: group.identifier)
        notes = try ([main] + children).map { node in
            let original = try XCTUnwrap(node.originalBundleID)
            let target = try BundleTarget(path: node.path, kind: node.kind == .mainApplication ? .application : .appExtension,
                parentPath: node.parentPath, originalBundleID: original, effectiveBundleID: .init(original.rawValue),
                appGroups: [authorized], entitlements: .init(entries: [.init(key: "get-task-allow", value: .boolean(true))]))
            let tasks = node.kind == .mainApplication
                ? [original.rawValue, original.rawValue + ".refresh", "com.other.job"]
                : [original.rawValue + ".refresh"]
            return IdentifierPlanner.Metadata(target: target, infoPlistDigest: node.infoPlistDigest, schedulerIdentifiers: tasks)
        }
        namespace = try PortalBundleIdentifier(rawValue: "com.example.bystore.local")
        self.device = device
        self.team = team
        self.group = group
        if update {
            let extensionRows = try children.map { node in
                try InstalledExtensionRecord(path: node.path, parentPath: mainPath, originalBundleID: XCTUnwrap(node.originalBundleID),
                    effectiveBundleID: .init(installedKey.effectiveBundleID.rawValue + ".existing"), appGroups: [group.key.identity])
            }
            installed = try .init(installedApplicationID: .init(Self.id(25)), key: installedKey, revision: .init(rawValue: 8),
                scope: scope, mainBundlePath: mainPath, originalMainBundleID: mainID, extensions: extensionRows,
                appGroups: [group.key.identity], profileBindings: [], version: "2.0", installedAt: time,
                activity: .active, evidence: .init(level: .independentlyObserved))
        } else {
            installed = nil
        }
    }

    func plan(metadata: [IdentifierPlanner.Metadata]? = nil, choice: IdentifierPlanner.Choice = .saved,
              pages: [PortalSnapshot]? = nil, groups: [PortalAppGroupDescriptor]? = nil,
              occupied: Set<InstalledApplicationKey> = [], appRevision: ConfigurationRevision? = nil,
              at now: MonotonicInstant = .init(uptimeNanoseconds: 2)) throws -> IdentifierPlanner.Plan {
        let inventory = try IdentifierPlanner.Inventory(context: frozen.context, applicationScope: frozen.application.scope,
            applicationRevision: appRevision ?? frozen.application.revision, portalScope: account, appIDPages: pages ?? [page([])],
            groups: groups ?? [group], device: device, occupied: occupied, installed: installed)
        return try IdentifierPlanner.plan(stage: stage, manifest: manifest, configuration: frozen, inventory: inventory,
            metadata: metadata ?? notes, choice: choice, discoveryNamespace: namespace, at: now)
    }

    func page(_ resources: [PortalAppIDDescriptor], offset: UInt32 = 0, limit: UInt16 = 50,
              revision: UInt64 = 1, more: Bool = false) throws -> PortalSnapshot {
        try .init(scope: account, kind: .appID, revision: .init(rawValue: revision), page: .init(offset: offset, limit: limit),
            resources: resources.map(PortalResource.appID),
            nextPage: more ? .init(offset: offset + UInt32(resources.count), limit: limit) : nil, fetchedAt: time)
    }

    func portalRecord(_ bundle: String, key: String = "the-app-id") throws -> PortalAppIDDescriptor {
        try .init(recordID: .init(Self.id(30)), key: .init(accountTeam: team, kind: .appID, resourceID: key),
            bundleIdentifier: .init(rawValue: bundle), displayName: .init(rawValue: "Fixture"), capabilities: [],
            appGroupKeys: [], version: .unversioned)
    }

    private static func target(path: BundleRelativePath, id: OriginalBundleID,
                               parent: BundleRelativePath? = nil, sequence: UInt8) throws -> ManifestTarget {
        try .init(path: path, kind: parent == nil ? .mainApplication : .appExtension, parentPath: parent, originalBundleID: id,
            executablePath: .init(rawValue: path.rawValue + "/Demo"), executableDigest: digest(sequence),
            infoPlistDigest: digest(sequence+40), byteCount: 2)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0x40,0,0x80,0,0,0,0,0,0,value))
    }
    static func digest(_ value: UInt8) throws -> SHA256Digest { try .init(bytes: Data(repeating: value, count: 32)) }
}

private struct IdentifierConfiguration: ConfigurationPort {
    let value: ConfigSnapshot
    init(_ value: ConfigSnapshot) { self.value = value }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw ConfigurationUnavailable() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw ConfigurationUnavailable() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw ConfigurationUnavailable() }

    private struct ConfigurationUnavailable: Error {}
}
