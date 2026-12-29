import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor final class BSTCFG0024Tests: XCTestCase {
    func testScopedExportRoundTripsExactTypedFieldsAndAllSelectedRegistryRows() async throws {
        let f = try PreferenceTransferFixture()
        let preview = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: true))
        let exported = try await f.exported(preview)
        XCTAssertEqual(exported.settingIDs, [f.first])
        XCTAssertTrue(exported.includesProviderRegistry)
        XCTAssertEqual(exported.excludedCompatibilityEntryCount, 1)
        let text = try XCTUnwrap(String(data: exported.bytes, encoding: .utf8))
        for privateValue in ["private-sentinel", f.scope.identity.installationID.rawValue.uuidString, f.second.rawValue] {
            XCTAssertFalse(text.contains(privateValue))
        }
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: exported.bytes) as? [String: Any])
        let rows = try XCTUnwrap(decoded["providerRegistry"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["name"] as? String }, ["Primary", "Secondary"])
        XCTAssertEqual(rows.compactMap { $0["isHidden"] as? Bool }, [false, true])

        let target = try PreferenceTransferFixture(initial: false)
        XCTAssertNotEqual(target.scope, f.scope)
        let candidate = try await target.preview(.importPreferences(exported.bytes))
        let report = try await target.saved(candidate)
        XCTAssertEqual(report.savedSnapshot.setting(target.first)?.value.booleanValue, true)
        XCTAssertEqual(report.savedSnapshot.setting(target.second)?.value.booleanValue, false)
        XCTAssertEqual(report.savedSnapshot.providerRegistry, f.snapshot.providerRegistry)
        XCTAssertEqual(report.savedSnapshot.compatibilityEntries, target.snapshot.compatibilityEntries)
        XCTAssertEqual(report.savedSnapshot.scope, target.scope)
        XCTAssertEqual(report.savedSnapshot.revision.rawValue, 2)
        let effects = await target.provider.applied
        XCTAssertEqual(effects.map(\.scope), [target.scope])
        XCTAssertEqual(effects.first?.providerRegistryCandidate, f.snapshot.providerRegistry)
    }

    func testSelectedExportDisclosesRegistryExclusionAndChangesNothing() async throws {
        let f = try PreferenceTransferFixture()
        let preview = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: false))
        let exported = try await f.exported(preview)
        XCTAssertFalse(exported.includesProviderRegistry)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: exported.bytes) as? [String: Any])
        XCTAssertNil(decoded["providerRegistry"])
        let saved = try await f.repository.snapshot(f.scope)
        XCTAssertEqual(saved, f.snapshot)
        let commits = await f.repository.commits
        XCTAssertEqual(commits, 0)
    }

    func testSensitiveSelectionAndPrivateRegistryRejectEntireOrdinaryExport() async throws {
        let f = try PreferenceTransferFixture(privateRegistry: true)
        await expect(.userRejected) {
            _ = try await f.preview(.exportPreferences(settingIDs: [f.first, f.sensitive], includeProviderRegistry: false))
        }
        await expect(.userRejected) {
            _ = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: true))
        }
        let saved = try await f.repository.snapshot(f.scope)
        XCTAssertEqual(saved.providerRegistry, f.snapshot.providerRegistry)
        XCTAssertEqual(saved.settings, f.snapshot.settings)
    }

    func testMalformedDuplicateAndUnknownFieldsAreRejectedWithoutPartialAcceptance() async throws {
        let f = try PreferenceTransferFixture()
        let draft = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: false))
        let export = try await f.exported(draft)
        let canonical = try XCTUnwrap(String(data: export.bytes, encoding: .utf8))
        let bad = [
            "{\"scope\":",
            canonical.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2"),
            canonical.replacingOccurrences(of: "\"scope\":\"global\"", with: "\"scope\":\"global\",\"scope\":\"device\""),
            canonical.replacingOccurrences(of: "\"scope\":\"global\"", with: "\"scope\":\"global\",\"private-sentinel-key\":true"),
            canonical.replacingOccurrences(of: "\"identifier\":\"SET-024\"", with: "\"identifier\":\"SET-999\""),
            canonical.replacingOccurrences(of: "\"identifier\":\"SET-024\"", with: "\"identifier\":\"SET-024\",\"credential\":\"private-sentinel\""),
            canonical.replacingOccurrences(of: "\"value\":true", with: "\"value\":\"true\"")
        ]
        for invalid in bad {
            XCTAssertNotEqual(invalid, canonical)
            await expect(.invalidInput) { _ = try await f.preview(.importPreferences(Data(invalid.utf8))) }
        }
        let stored = try await f.repository.snapshot(f.scope)
        XCTAssertEqual(stored, f.snapshot)
    }

    func testCanonicalAliasImportsButDuplicateLogicalIdentifiersReject() async throws {
        let f = try PreferenceTransferFixture()
        let out = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: false))
        let bytes = try await f.exported(out).bytes
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let entries = try XCTUnwrap(root["entries"] as? [[String: Any]])
        var alias = try XCTUnwrap(entries.first)
        alias["identifier"] = "legacyChoice"
        root["entries"] = [alias]
        let accepted = try await f.preview(.importPreferences(JSONSerialization.data(withJSONObject: root)))
        XCTAssertEqual(accepted.settingIDs, [f.first])
        root["entries"] = entries + [alias]
        await expect(.invalidInput) {
            _ = try await f.preview(.importPreferences(JSONSerialization.data(withJSONObject: root)))
        }
        let saved = try await f.saved(accepted)
        XCTAssertEqual(saved.savedSnapshot.setting(f.first)?.value.booleanValue, true)
    }

    func testResetRequiresExactDecisionAndPreservesUnselectedStateAndOtherScope() async throws {
        let f = try PreferenceTransferFixture()
        let preview = try await f.preview(.reset(settingIDs: [f.first], clearProviderRegistry: false))
        let unrelatedBefore = try await f.repository.snapshot(f.otherScope)
        let forged = f.answer(preview, attempt: .init(UUID()))
        await expect(.staleGeneration) { _ = try await f.flow.confirm(forged) }
        let before = try await f.repository.snapshot(f.scope)
        XCTAssertEqual(before, f.snapshot)
        let report = try await f.saved(preview)
        XCTAssertEqual(report.savedSnapshot.setting(f.first)?.value.booleanValue, false)
        XCTAssertEqual(report.savedSnapshot.setting(f.second)?.value.booleanValue, true)
        XCTAssertEqual(report.savedSnapshot.setting(f.sensitive), f.snapshot.setting(f.sensitive))
        XCTAssertEqual(report.savedSnapshot.compatibilityEntries, f.snapshot.compatibilityEntries)
        XCTAssertEqual(report.savedSnapshot.providerRegistry, f.snapshot.providerRegistry)
        let unrelatedAfter = try await f.repository.snapshot(f.otherScope)
        XCTAssertEqual(unrelatedAfter, unrelatedBefore)
        await expect(.staleGeneration) { _ = try await f.saved(preview) }
        let commits = await f.repository.commits
        XCTAssertEqual(commits, 1)
    }

    func testExplicitRegistryResetIsGlobalAndDoesNotResetScalars() async throws {
        let f = try PreferenceTransferFixture()
        await expect(.invalidInput) {
            _ = try await f.preview(.reset(settingIDs: [], clearProviderRegistry: true), scope: f.otherScope)
        }
        let p = try await f.preview(.reset(settingIDs: [], clearProviderRegistry: true))
        XCTAssertTrue(p.changesProviderRegistry)
        let result = try await f.saved(p)
        XCTAssertEqual(result.savedSnapshot.providerRegistry, .empty)
        XCTAssertEqual(result.savedSnapshot.settings, f.snapshot.settings)
        XCTAssertEqual(result.savedSnapshot.compatibilityEntries, f.snapshot.compatibilityEntries)
    }

    func testBothRevisionAndGenerationAreRevalidatedBeforeHandoff() async throws {
        let f = try PreferenceTransferFixture()
        let p = try await f.preview(.exportPreferences(settingIDs: [f.first], includeProviderRegistry: false))
        await f.repository.retireGeneration()
        await expect(.staleGeneration) { _ = try await f.exported(p) }
        let other = try PreferenceTransferFixture()
        let reset = try await other.preview(.reset(settingIDs: [other.first], clearProviderRegistry: false))
        try await other.repository.advanceRevision(for: other.scope)
        await expect(.staleGeneration) { _ = try await other.saved(reset) }
        let stored = try await other.repository.snapshot(other.scope)
        XCTAssertEqual(stored.setting(other.first)?.value.booleanValue, true)
    }

    func testProtectedArtifactUsesOriginalOwnerPlanAndTypedUnavailable() async throws {
        let f = try PreferenceTransferFixture()
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: .init(bytes: Data(repeating: 3, count: 32))),
            kind: .init("configuration-candidate")), byteCount: 12, storageReferenceID: UUID())
        await expect(.unavailable) { _ = try await f.preview(.importProtectedArtifact(artifact)) }
        try await f.repository.admit(artifact, context: f.context(for: f.snapshot))
        let preview = try await f.preview(.importProtectedArtifact(artifact))
        let stored = try await f.saved(preview)
        XCTAssertEqual(stored.savedSnapshot.setting(f.first)?.value.booleanValue, false)
        let imported = await f.repository.committedArtifact
        XCTAssertEqual(imported, artifact)
    }

    func testDeclineCancellationAndUnknownCommitNeverReplay() async throws {
        let f = try PreferenceTransferFixture()
        let p = try await f.preview(.reset(settingIDs: [f.first], clearProviderRegistry: false))
        await expect(.userRejected) { _ = try await f.flow.confirm(f.answer(p, choice: .reject)) }
        await expect(.staleGeneration) { _ = try await f.saved(p) }
        let expired = MonotonicDeadline(instant: f.clock.now())
        await expect(.deadlineExceeded) { _ = try await f.preview(.reset(settingIDs: [f.first], clearProviderRegistry: false), deadline: expired) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await f.preview(.reset(settingIDs: [f.first], clearProviderRegistry: false))
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        let pending = try await f.preview(.reset(settingIDs: [f.first], clearProviderRegistry: false))
        await f.repository.injectUnknownCommit()
        await expect(.unknownOutcome) { _ = try await f.saved(pending) }
        await expect(.staleGeneration) { _ = try await f.saved(pending) }
        let commits = await f.repository.commits
        XCTAssertEqual(commits, 1)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct TransferTestClock: MonotonicClock, ConfigurationWorkflowClock {
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 12) }
    func now() -> Date { wall }
}

private struct PreferenceTransferFixture: Sendable {
    let first = try! SettingID("SET-024")
    let second = try! SettingID("SET-025")
    let sensitive = try! SettingID("SET-026")
    let clock = TransferTestClock()
    private let operation = OperationID(UUID())
    let scope: SettingScope
    let otherScope: SettingScope
    let snapshot: ConfigSnapshot
    let repository: PreferenceTestRepository
    let provider = PreferenceTestProvider()
    let flow: ConfigurationImportExportReset

    init(initial: Bool = true, privateRegistry: Bool = false) throws {
        let first = self.first, second = self.second, sensitive = self.sensitive
        let definition: (SettingID, SettingValueKind, ConfigurationDefault) throws -> SettingDefinition = { id, kind, value in
            try .init(id: id, valueKind: kind, defaultValue: value, businessOwner: .application,
                scopes: [.global, .device], migration: .explicitAliasMapping, effect: .none, transition: .none)
        }
        let schema = try SettingSchema(descriptors: [
            .init(definition: definition(first, .boolean, .value(.init(boolean: false))), aliases: ["legacyChoice"]),
            .init(definition: definition(second, .boolean, .value(.init(boolean: false)))),
            .init(definition: definition(sensitive, .string, .absent), isSensitive: true)
        ])
        let installation = InstallationID(UUID())
        scope = try .init(installationID: installation)
        otherScope = try .init(identity: .init(installationID: installation, deviceID: .init(UUID())))
        let rows = try [
            ProviderRegistryEntry(id: UUID(uuidString: "171A9FEC-F4EB-4D76-9FA1-7DBF109810E7")!, name: "Primary",
                endpoint: .init(privateRegistry ? "https://provider.private-sentinel.local/v3" : "https://public.example.com/v3")),
            ProviderRegistryEntry(id: UUID(uuidString: "DBB2B34F-4247-46E4-AC05-A8654C622949")!, name: "Secondary",
                endpoint: .init("https://provider.example.com/v3"), isHidden: true)
        ]
        snapshot = try Self.snapshot(scope: scope, first: first, second: second, sensitive: sensitive, flags: initial,
            registry: initial ? ProviderRegistrySnapshot(entries: rows) : .empty)
        let other = try Self.snapshot(scope: otherScope, first: first, second: second, sensitive: sensitive, flags: true)
        repository = PreferenceTestRepository(schema: schema, first: first, states: [scope: snapshot, otherScope: other], wall: clock.wall)
        let service = try ConfigurationService(repository: repository, schema: schema,
            ownerPorts: [.init(owner: .anisette, port: provider)], clock: clock)
        let clock = self.clock
        flow = .init(configuration: service, schema: schema, clock: clock, wallClock: { clock.wall })
    }

    private static func snapshot(scope: SettingScope, first: SettingID, second: SettingID, sensitive: SettingID,
                                 flags: Bool, registry: ProviderRegistrySnapshot? = nil) throws -> ConfigSnapshot {
        try .init(id: .init(scope: scope.identity, schemaVersion: 1, revision: .init(rawValue: 1)), scope: scope,
            settings: [ConfigurationSetting(identity: .init(id: first, scope: scope), value: .init(boolean: flags), businessOwner: .application),
                       ConfigurationSetting(identity: .init(id: second, scope: scope), value: .init(boolean: flags), businessOwner: .application),
                       ConfigurationSetting(identity: .init(id: sensitive, scope: scope), value: .init(string: "private-sentinel-value"), businessOwner: .application)],
            compatibilityEntries: [.init(legacyKey: "unknown-private-sentinel", value: .init(string: "opaque-private-sentinel"))],
            providerRegistry: registry)
    }

    func context(for snapshot: ConfigSnapshot) throws -> FrozenContext {
        try .init(operationID: operation, scope: snapshot.scope.identity, configurationRevision: snapshot.revision,
            generations: .init(), deadline: .init(instant: clock.wall.addingTimeInterval(60)), interactionPolicy: .foreground)
    }

    func preview(_ request: ConfigurationImportExportReset.Request, scope: SettingScope? = nil,
                 deadline: MonotonicDeadline = .init(instant: .init(uptimeNanoseconds: 100))) async throws
        -> ConfigurationImportExportReset.Preview {
        let base = try await repository.snapshot(scope ?? self.scope)
        return try await flow.preview(request, scope: base.scope, expected: base.id,
            context: context(for: base), attemptID: .init(UUID()), deadline: deadline)
    }

    func answer(_ preview: ConfigurationImportExportReset.Preview, attempt: AttemptID? = nil,
                choice: DecisionChoice = .approve) -> DecisionAnswer {
        let request = preview.decision
        return .init(requestID: request.id, operationID: request.operationID, attemptID: attempt ?? request.attemptID,
            generations: request.generations, choice: choice)
    }

    func exported(_ preview: ConfigurationImportExportReset.Preview) async throws -> ConfigurationPreferencesExport {
        guard case .exported(let output) = try await flow.confirm(answer(preview)) else { throw Self.failure(.invariantViolation) }
        return output
    }

    func saved(_ preview: ConfigurationImportExportReset.Preview) async throws -> ConfigurationPlanApplyResult {
        guard case .saved(let output) = try await flow.confirm(answer(preview)) else { throw Self.failure(.invariantViolation) }
        return output
    }

    static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .configuration, code: code, phase: .committing, retry: .never,
            effectCertainty: code == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none))
    }
}

private actor PreferenceTestRepository: ConfigurationPort {
    private let schema: SettingSchema
    private let first: SettingID
    private var states: [SettingScope: ConfigSnapshot]
    private let wall: Date
    private var generationIsCurrent = true
    private var unknown = false
    private var authorizedArtifact: (ArtifactRef, FrozenContext)?
    private(set) var commits = 0
    private(set) var committedArtifact: ArtifactRef?

    init(schema: SettingSchema, first: SettingID, states: [SettingScope: ConfigSnapshot], wall: Date) {
        self.schema = schema
        self.first = first
        self.states = states
        self.wall = wall
    }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let state = states[scope], schema.validateSnapshot(state).isEmpty else {
            throw PreferenceTransferFixture.failure(.unavailable)
        }
        return state
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        guard generationIsCurrent else { throw PreferenceTransferFixture.failure(.staleGeneration) }
        let current = try snapshot(draft.scope)
        let validated = try schema.validate(ConfigurationCandidate(draft: draft), against: current,
            expectedRevision: expectedRevision, currentGenerations: .init(), at: wall)
        guard validated.isValid else { throw PreferenceTransferFixture.failure(.invalidInput) }
        return try .init(id: UUID(), validation: draft.validate(against: current, definitions: definitions,
            expectedRevision: expectedRevision, currentGenerations: .init(), at: wall))
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        let current = try snapshot(plan.scope)
        try plan.validateForCommit(current: current, currentGenerations: .init(), at: wall)
        let draft = try ConfigDraft(scope: plan.scope, baseSnapshotID: current.id, context: plan.validation.context,
            changes: plan.validation.changes, providerRegistry: plan.providerRegistryCandidate)
        let checked = try schema.validate(ConfigurationCandidate(draft: draft), against: current,
            expectedRevision: current.revision.rawValue, currentGenerations: .init(), at: wall)
        let proposed = try XCTUnwrap(checked.proposedSnapshot)
        let saved = try ConfigSnapshot(id: plan.proposedSnapshotID, scope: current.scope, settings: proposed.settings,
            compatibilityEntries: current.compatibilityEntries, applicationLaunchState: current.applicationLaunchState,
            providerRegistry: plan.providerRegistryCandidate ?? current.providerRegistry)
        states[plan.scope] = saved
        commits += 1
        committedArtifact = plan.importCandidate?.artifact
        if unknown { throw PreferenceTransferFixture.failure(.unknownOutcome) }
        return saved
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        guard let (artifact, context) = authorizedArtifact, file == artifact else {
            throw PreferenceTransferFixture.failure(.unavailable)
        }
        let current = try snapshot(scope)
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: current.id, context: context,
            changes: [.reset(.init(id: first, scope: scope))])
        let plan = try preview(draft, expectedRevision: current.revision.rawValue)
        return try .init(id: plan.id, validation: plan.validation, importCandidate: .init(artifact: file, targetScope: scope))
    }

    func retireGeneration() { generationIsCurrent = false }
    func injectUnknownCommit() { unknown = true }
    func admit(_ artifact: ArtifactRef, context: FrozenContext) { authorizedArtifact = (artifact, context) }

    func advanceRevision(for scope: SettingScope) throws {
        let current = try snapshot(scope)
        states[scope] = try .init(id: .init(scope: scope.identity, schemaVersion: current.schemaVersion,
            revision: current.revision.successor()), scope: scope, settings: current.settings,
            compatibilityEntries: current.compatibilityEntries, providerRegistry: current.providerRegistry)
    }

    private var definitions: [SettingID: SettingDefinition] {
        Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map { ($0.id, $0.definition) })
    }
}

private actor PreferenceTestProvider: ConfigurationOwnerTransitionPort {
    private(set) var applied: [ConfigurationOwnerChangeRequest] = []

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { applied.append(request) }
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { throw PreferenceTransferFixture.failure(.invariantViolation) }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { throw PreferenceTransferFixture.failure(.invariantViolation) }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        throw PreferenceTransferFixture.failure(.invariantViolation)
    }
}
