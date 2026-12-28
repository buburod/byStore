@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0018Tests: XCTestCase {
    func testFreeEstimateReservesByStoreAndOnlyOffersOwnedEligibleDeactivations() async throws {
        let f = try LimitsFixture()
        let first = try f.slot("Alpha")
        let second = try f.slot("Zulu")
        let paid = try f.slot("Paid", otherTeam: true, program: .paid)
        let inactive = try f.slot("Inactive", activity: .inactive)
        let historical = try f.slot("Historical", activity: .tombstone)
        let saved = try f.saved()
        let inputs = [second, paid, first, inactive, historical]
        let request = try f.request(.install(key: f.key("Candidate"), manifest: f.manifest()))
        let result = try await f.workflow(f.owner(slots: inputs), configuration: LimitsConfiguration(saved)).evaluate(request)
        XCTAssertEqual(result.standardLimit.value, 3)
        XCTAssertEqual(result.standardLimit.scope, f.context.scope)
        XCTAssertEqual(result.reservedSlots, 3)
        XCTAssertEqual(result.requiredAdditionalSlots, 1)
        XCTAssertEqual(result.eligibility, .deactivationRequired)
        XCTAssertEqual(result.deactivationCandidates, [f.binding(first), f.binding(second)])
        XCTAssertFalse(result.includesExtensions)
        f.assertRedacted(result)
        let reverse = try await f.workflow(f.owner(slots: Array(inputs.reversed())), configuration: LimitsConfiguration(saved))
            .evaluate(request)
        XCTAssertEqual(result, reverse)
    }

    func testKnownByStoreSlotCountsOnceAndAnExactReplacementDoesNotConsumeAnotherSlot() async throws {
        let f = try LimitsFixture()
        let own = try f.slot("Host")
        let replace = try f.slot("Existing")
        let unrelated = try f.slot("ForeignFree", otherTeam: true)
        let owner = try f.owner(slots: [own, replace, unrelated])
        let workflow = f.workflow(owner, configuration: LimitsConfiguration(try f.saved()))
        let result = try await workflow.evaluate(f.request(.reuse(f.binding(replace))))
        XCTAssertEqual(result.reservedSlots, 3)
        XCTAssertEqual(result.requiredAdditionalSlots, 0)
        XCTAssertEqual(result.eligibility, .withinStandardLimit)
        XCTAssertTrue(result.deactivationCandidates.isEmpty)
    }

    func testFreshInstallCannotTreatReservedByStoreSlotAsAnApprovedReplacement() async throws {
        let f = try LimitsFixture()
        let workflow = f.workflow(try f.owner(), configuration: LimitsConfiguration(try f.saved()))
        let request = try f.request(.install(key: f.key("Host"), manifest: f.manifest()))
        await f.expect(.staleGeneration) { _ = try await workflow.evaluate(request) }
    }

    func testFreeAccountNeverOffersAnotherTeamsSlotToFreeSpace() async throws {
        let f = try LimitsFixture()
        let foreign = try f.slot("ForeignFree", otherTeam: true)
        let unknown = try f.slot("Unclassified", otherTeam: true, program: .unknown)
        let workflow = f.workflow(try f.owner(slots: [foreign, unknown]), configuration: LimitsConfiguration(try f.saved()))
        let result = try await workflow.evaluate(f.request(.install(key: f.key("Candidate"), manifest: f.manifest())))
        XCTAssertEqual(result.reservedSlots, 3)
        XCTAssertEqual(result.eligibility, .insufficientKnownSlots)
        XCTAssertTrue(result.deactivationCandidates.isEmpty)
    }

    func testPaidAndUnknownMembershipsHaveDifferentEligibilityWithAbsentLimit() async throws {
        let f = try LimitsFixture()
        let saved = try f.saved()
        let request = try f.request(.install(key: f.key("Candidate"), manifest: f.manifest()))
        let paid = try await f.workflow(f.owner(program: .paid), configuration: LimitsConfiguration(saved)).evaluate(request)
        let unknown = try await f.workflow(f.owner(program: nil), configuration: LimitsConfiguration(saved)).evaluate(request)
        XCTAssertNil(paid.standardLimit.value)
        XCTAssertNil(unknown.standardLimit.value)
        XCTAssertEqual(paid.eligibility, .noFreeAccountLimit)
        XCTAssertEqual(unknown.eligibility, .membershipUnknown)
    }

    func testLegacyExtensionsAreCountedForHistoricalAccountingOnly() async throws {
        let f = try LimitsFixture()
        let record = try f.slot("Extensions", extensions: 2)
        let request = try f.request(.reuse(f.binding(record)))
        let saved = try f.saved()
        let old = try await f.workflow(f.owner(os: .init(major: 13, minor: 4), slots: [record]),
                                       configuration: LimitsConfiguration(saved)).evaluate(request)
        let supported = try await f.workflow(f.owner(slots: [record]), configuration: LimitsConfiguration(saved)).evaluate(request)
        XCTAssertTrue(old.includesExtensions)
        XCTAssertEqual(old.reservedSlots, 4)
        XCTAssertEqual(old.eligibility, .unsupportedOperatingSystem)
        XCTAssertFalse(supported.includesExtensions)
        XCTAssertEqual(supported.reservedSlots, 2)
        XCTAssertEqual(supported.eligibility, .withinStandardLimit)
    }

    func testCompatibilityNeedsCurrentActivePreferenceAndIndependentObservation() async throws {
        let f = try LimitsFixture()
        let devices = try [M11OperatingSystemVersion(major: 15), .init(major: 27)]
        let enabled = try f.saved(enabled: true)
        let disabled = try f.saved(enabled: false)
        let active = try f.activation(enabled, phase: .active)
        let pending = try f.activation(enabled, phase: .effectsPending)
        let independent = f.report(level: .independentlyObserved)
        let claim = f.report(level: .claim)
        let own = try f.slot("Host")
        let one = try f.slot("First")
        let two = try f.slot("Second")
        let request = try f.request(.install(key: f.key("Candidate"), manifest: f.manifest()))
        let cases: [(ConfigSnapshot, M11OperatingSystemVersion, ConfigurationObservation?, ActiveAppLimits.ExternalReport?,
                     ActiveAppLimits.Compatibility)] = [
            (disabled, devices[0], nil, independent, .notRequested),
            (enabled, devices[1], active, independent, .unavailableOnOperatingSystem),
            (enabled, devices[0], pending, independent, .awaitingActivation),
            (enabled, devices[0], active, nil, .unconfirmed),
            (enabled, devices[0], active, claim, .unconfirmed),
            (enabled, devices[0], active, independent, .independentlyReported(referenceLimit: 10)),
        ]
        for (saved, os, adoption, report, expected) in cases {
            let facts = try f.owner(os: os, slots: [own, one, two], adopted: adoption, external: report)
            let assessment = try await f.workflow(facts, configuration: LimitsConfiguration(saved)).evaluate(request)
            XCTAssertEqual(assessment.compatibility, expected)
            XCTAssertEqual(assessment.eligibility, .deactivationRequired)
            XCTAssertEqual(assessment.standardLimit.value, 3)
        }
    }

    func testWrongScopeOrStaleExternalReportCannotSupplyCompatibility() async throws {
        let f = try LimitsFixture()
        let saved = try f.saved(enabled: true)
        let active = try f.activation(saved, phase: .active)
        let os = try M11OperatingSystemVersion(major: 15)
        let wrong = DeviceRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: f.context.scope, generations: f.context.generations, deadline: f.context.deadline)
        let reports = [f.report(level: .independentlyObserved, context: wrong),
                       f.report(level: .independentlyObserved, at: .init(uptimeNanoseconds: 9))]
        for report in reports {
            let workflow = f.workflow(try f.owner(os: os, adopted: active, external: report), configuration: LimitsConfiguration(saved))
            await f.expect(.staleGeneration) { _ = try await workflow.evaluate(f.request()) }
        }
    }

    func testIndependentAbsenceFreesAccountingWithoutMutatingRecord() async throws {
        let f = try LimitsFixture()
        let record = try f.slot("Disappeared")
        let detection = try await f.detectAbsence(record.record)
        let withReadback = ActiveAppLimits.TrackedSlot(record: record.record, program: .free, detection: detection)
        let saved = try f.saved()
        let read = try await f.workflow(f.owner(slots: [withReadback]), configuration: LimitsConfiguration(saved)).evaluate(f.request())
        let cached = try await f.workflow(f.owner(slots: [record]), configuration: LimitsConfiguration(saved)).evaluate(f.request())
        XCTAssertEqual(read.reservedSlots, 1)
        XCTAssertEqual(cached.reservedSlots, 2)
        XCTAssertEqual(detection.retainedRecord, record.record)
        XCTAssertEqual(detection.presence, .absent)
    }

    func testPriorAccountGenerationCannotFreeACurrentlyReservedSlot() async throws {
        let f = try LimitsFixture()
        let record = try f.slot("OldReadback")
        let live = f.context.generations
        let old = ContextGenerations(account: .init(rawValue: 1), session: live.session, team: live.team,
                                     device: live.device, pairing: live.pairing)
        let staleDetection = try await f.detectAbsence(record.record, generations: old)
        let slot = ActiveAppLimits.TrackedSlot(record: record.record, program: .free, detection: staleDetection)
        let flow = f.workflow(try f.owner(slots: [slot]), configuration: LimitsConfiguration(try f.saved()))
        await f.expect(.staleGeneration) { _ = try await flow.evaluate(f.request()) }
    }

    func testRejectsWrongDeviceForeignRevisionAndUnsupportedManifest() async throws {
        let f = try LimitsFixture()
        let saved = try f.saved()
        let foreign = try f.slot("OtherDevice", device: .init(UUID()))
        let wrongScope = try f.owner(slots: [foreign])
        await f.expect(.staleGeneration) {
            _ = try await f.workflow(wrongScope, configuration: LimitsConfiguration(saved)).evaluate(f.request())
        }
        let exact = try f.slot("Exact")
        let stale = try InstalledApplicationRevisionBinding(installedApplicationID: exact.record.installedApplicationID,
            key: exact.record.key, revision: .init(rawValue: 2))
        let flow = f.workflow(try f.owner(slots: [exact]), configuration: LimitsConfiguration(saved))
        await f.expect(.staleGeneration) { _ = try await flow.evaluate(f.request(.reuse(stale))) }
        await f.expect(.invalidInput) {
            _ = try await flow.evaluate(f.request(.install(key: f.key("Candidate"), manifest: f.manifest(platform: "tvos"))))
        }
    }

    func testRejectsDuplicateAndOverLimitObservationsBeforeAccounting() async throws {
        let f = try LimitsFixture()
        let slot = try f.slot("Repeated")
        let saved = try f.saved()
        await f.expect(.conflictingIdentity) {
            _ = try await f.workflow(f.owner(slots: [slot, slot]), configuration: LimitsConfiguration(saved)).evaluate(f.request())
        }
        let tooMany = Array(repeating: slot, count: DeviceQueryObservation.maximumCollectionItems + 1)
        await f.expect(.invalidInput) {
            _ = try await f.workflow(f.owner(slots: tooMany), configuration: LimitsConfiguration(saved)).evaluate(f.request())
        }
        let limit = DeviceQueryObservation.maximumCollectionItems
        let exact = try (0..<limit).map { try f.slot("Boundary\($0)") }
        let result = try await f.workflow(f.owner(slots: exact), configuration: LimitsConfiguration(saved)).evaluate(f.request())
        XCTAssertEqual(result.reservedSlots, Int64(limit + 1))
    }

    func testConfigurationAndOwnerRevisionsMustBothRemainCurrent() async throws {
        let f = try LimitsFixture()
        let first = try f.saved()
        let next = try f.saved(revision: 2)
        let facts = try f.owner()
        let changedConfig = LimitsConfiguration(first, next: next)
        await f.expect(.staleGeneration) { _ = try await f.workflow(facts, configuration: changedConfig).evaluate(f.request()) }
        let changedOwner = try ActiveAppLimits.OwnerRevision(context: f.context, inventory: facts.revision.inventory.successor())
        await f.expect(.staleGeneration) {
            _ = try await f.workflow(facts, configuration: LimitsConfiguration(first), revision: changedOwner).evaluate(f.request())
        }
    }

    func testCancellationAndExpiryAfterAnAwaitPublishNoAssessment() async throws {
        let f = try LimitsFixture()
        let owner = try f.owner()
        let config = LimitsConfiguration(try f.saved())
        let request = try f.request()
        let pause = LimitsPause()
        let suspended = ActiveAppLimits(configuration: config, clock: f.clock, read: { _ in
            await pause.suspend()
            return owner
        }, current: { _ in
            XCTFail("Cancelled assessment reached final currentness read")
            return owner.revision
        })
        let task = Task { try await suspended.evaluate(request) }
        await pause.waitForSuspension()
        task.cancel()
        await pause.resume()
        await f.expect(.cancelled) { _ = try await task.value }
        let expired = ActiveAppLimits(configuration: config, clock: f.clock, read: { _ in
            f.clock.advance(to: f.context.deadline.instant)
            return owner
        }, current: { _ in
            XCTFail("Expired assessment reached final currentness read")
            return owner.revision
        })
        await f.expect(.deadlineExceeded) { _ = try await expired.evaluate(request) }
    }

    func testPrivateStoreAndCompleteM02SnapshotSupplyReadOnlyAssessment() async throws {
        let local = try InstalledRepositoryFixture()
        defer { local.persistence.cleanup() }
        let f = try LimitsFixture(installation: local.persistence.installation, device: local.key.deviceID)
        let store = try await local.open()
        let owner = try local.owner(store)
        let record = try local.record(1)
        let install = try await local.completion(.install, owner: owner)
        _ = try await owner.commitOutcome(install, installedState: local.observation(install, current: record),
                                           holds: [], recovery: local.eventResources)
        let before = try await store.recoveryStoreRevision(schema: local.schema)
        let schema = try SettingSchema(registry: M11Settings.configurationRegistry())
        let deviceGeneration = ContextGenerations(device: f.context.generations.device)
        try await local.fence.replace(deviceGeneration, for: f.deviceScope.identity)
        let settings = ConfigurationRepository(store: store, schema: local.schema, settingSchema: schema,
            currentGenerations: deviceGeneration,
            clock: f.clock, generationFence: local.fence)
        let config = try ConfigurationService(repository: settings, schema: schema, ownerPorts: [])
        let saved = try await config.snapshot(f.deviceScope)
        let expected = try ActiveAppLimits.Request(context: f.context, configurationRevision: saved.revision)
        let flow = ActiveAppLimits(configuration: config, clock: f.clock, read: { context in
            let current = try await local.read(owner)
            let row = try XCTUnwrap(current)
            let inventory = try await store.recoveryStoreRevision(schema: local.schema)
            XCTAssertEqual(context, f.context)
            return try f.owner(slots: [.init(record: row, program: .free)], inventory: inventory)
        }, current: { context in
            try await .init(context: context, inventory: store.recoveryStoreRevision(schema: local.schema))
        })
        let result = try await flow.evaluate(expected)
        XCTAssertEqual(result.savedConfiguration, saved.id)
        XCTAssertEqual(result.compatibility, .notRequested)
        XCTAssertEqual(result.reservedSlots, 2)
        let after = try await store.recoveryStoreRevision(schema: local.schema)
        let retained = try await local.read(owner)
        XCTAssertEqual(after, before)
        XCTAssertEqual(retained, record)
        try await store.close()
    }
}

private struct LimitsFixture: Sendable {
    let context: DeviceRequestContext
    let deviceScope: SettingScope
    let membershipID = TeamMembershipID(UUID())
    let persistenceSchema = StoreSchemaID(rawValue: UUID())
    let clock = LimitsClock()
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    init(installation: InstallationID = .init(UUID()), device: DeviceID = .init(UUID())) throws {
        let scope = try Scope(installationID: installation, accountID: .init(UUID()), teamID: .init("PRIVATE-LIMIT-TEAM"),
                              deviceID: device)
        context = DeviceRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: scope, generations: .init(account: .init(rawValue: 2), session: .init(rawValue: 3), team: .init(rawValue: 4),
                                             device: .init(rawValue: 5), pairing: .init(rawValue: 6)),
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        deviceScope = try SettingScope(installationID: installation, deviceID: device)
    }

    func key(_ name: String, device: DeviceID? = nil) -> InstalledApplicationKey {
        InstalledApplicationKey(deviceID: device ?? context.scope.deviceID!, effectiveBundleID: .init(rawValue: "example.private.limit.\(name)"))
    }

    func slot(_ name: String, device: DeviceID? = nil, otherTeam: Bool = false,
              program: AppleDeveloperProgram = .free, activity: InstalledApplicationActivity = .active,
              extensions: Int = 0) throws -> ActiveAppLimits.TrackedSlot {
        let key = self.key(name, device: device)
        let scope = try Scope(installationID: context.scope.installationID,
            accountID: otherTeam ? .init(UUID()) : context.scope.accountID, teamID: otherTeam ? .init("PRIVATE-OTHER-TEAM") : context.scope.teamID,
            deviceID: key.deviceID, appID: .installed(key))
        let main = try BundleRelativePath(rawValue: "Payload/Private.app")
        let extensions = try (0..<extensions).map {
            try InstalledExtensionRecord(path: .init(rawValue: "Payload/Private.app/PlugIns/Private\($0).appex"), parentPath: main,
                originalBundleID: .init(rawValue: "example.private.ext\($0)"), effectiveBundleID: .init(rawValue: "example.private.limit.ext\($0)"))
        }
        let record = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: key,
            revision: .init(rawValue: 1), scope: scope, mainBundlePath: main, originalMainBundleID: .init(rawValue: "example.private.original"),
            extensions: extensions, profileBindings: [], version: "PrivateLimitVersion", installedAt: date,
            activity: activity, evidence: .init(level: .independentlyObserved))
        return .init(record: record, program: program)
    }

    func binding(_ slot: ActiveAppLimits.TrackedSlot) -> InstalledApplicationRevisionBinding {
        .init(installedApplicationID: slot.record.installedApplicationID, key: slot.record.key, revision: slot.record.revision)
    }

    func manifest(platform: String = "ios") throws -> BundleManifest {
        let digest = try SHA256Digest(bytes: Data(repeating: 19, count: 32))
        let root = try ManifestTarget(path: .init(rawValue: "Payload/Private.app"), kind: .mainApplication,
            originalBundleID: .init(rawValue: "example.private.original"), executablePath: .init(rawValue: "Payload/Private.app/Private"),
            executableDigest: digest, infoPlistDigest: digest, resources: [], byteCount: 1)
        return try BundleManifest(id: .init(digest: digest), artifactID: .init(digest: .init(digest: digest), kind: .init("ipa")),
            revision: 1, originalMainBundleID: .init(rawValue: "example.private.original"), targets: [root],
            platform: .init(platform), expandedByteCount: 1)
    }

    func request(_ proposal: ActiveAppLimits.Proposal? = nil) throws -> ActiveAppLimits.Request {
        try .init(context: context, configurationRevision: .init(rawValue: 1), proposal: proposal)
    }

    func owner(os: M11OperatingSystemVersion? = nil, program: AppleDeveloperProgram? = .free,
               slots: [ActiveAppLimits.TrackedSlot] = [], adopted: ConfigurationObservation? = nil,
               external: ActiveAppLimits.ExternalReport? = nil, inventory: StoreRevision? = nil) throws -> ActiveAppLimits.OwnerSnapshot {
        let revision = try inventory ?? StoreRevision(schemaID: persistenceSchema, schemaVersion: 21,
            scope: Scope(installationID: context.scope.installationID), generations: ContextGenerations(), value: 9)
        let membership = try program.map {
            try TeamMembershipSnapshot(reference: .init(membershipID: membershipID,
                accountTeam: .init(accountID: context.scope.accountID!, appleTeamID: context.scope.teamID!), revision: .init(rawValue: 1)),
                displayName: "Private Membership", kind: .individual, program: $0, fetchedAt: date)
        }
        return try .init(revision: .init(context: context, inventory: revision), operatingSystem: os ?? .init(major: 15),
            membership: membership, byStoreSlot: key("Host"), slots: slots, configurationActivation: adopted, externalReport: external)
    }

    func saved(enabled: Bool? = nil, revision: UInt64 = 1) throws -> ConfigSnapshot {
        let settings: [ConfigurationSetting] = try enabled.map { value in
            let setting = try SettingID(M11Settings.appLimitDisabledSettingID)
            return [ConfigurationSetting(identity: .init(id: setting, scope: deviceScope), value: .init(boolean: value),
                                         businessOwner: .operations)]
        } ?? []
        return try ConfigSnapshot(id: .init(scope: deviceScope.identity, schemaVersion: 1, revision: .init(rawValue: revision)),
                                  scope: deviceScope, settings: settings)
    }

    func activation(_ saved: ConfigSnapshot, phase: ConfigurationObservationPhase) throws -> ConfigurationObservation {
        try .init(scope: saved.scope, snapshotID: saved.id, sequence: .init(rawValue: 1), phase: phase,
                  activeRevision: phase == .active ? saved.revision : nil, effectCertainty: .confirmed)
    }

    func report(level: EvidenceLevel, context: DeviceRequestContext? = nil, at: MonotonicInstant? = nil) -> ActiveAppLimits.ExternalReport {
        .init(context: context ?? self.context, observedAt: at ?? clock.now(), evidence: .init(level: level))
    }

    func workflow(_ owner: ActiveAppLimits.OwnerSnapshot, configuration: any ConfigurationPort,
                  revision: ActiveAppLimits.OwnerRevision? = nil) -> ActiveAppLimits {
        ActiveAppLimits(configuration: configuration, clock: clock, read: { _ in owner },
                        current: { _ in revision ?? owner.revision })
    }

    func detectAbsence(_ record: InstalledApplicationRecord, generations: ContextGenerations? = nil) async throws
        -> InstalledAppDetection.Result {
        let context = DeviceRequestContext(operation: context.operation, scope: record.scope,
            generations: generations ?? context.generations, deadline: context.deadline)
        let service = DeviceServiceID("com.apple.mobile.installation_proxy")
        let digest = try SHA256Digest(bytes: Data(repeating: 22, count: 32))
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "synthetic-limit"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-device", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "readback")
        let device = record.key.deviceID
        let capability = try CapabilityRequest(target: device, capability: .installedAppQuery, key: key, context: context)
        let selected = try CapabilitySnapshot(target: device, capability: .installedAppQuery, key: key,
            status: .qualified(.init(rawValue: UUID())), generations: context.generations, observedAt: clock.now(),
            expiresAt: context.deadline.instant)
        let lease = try DeviceLease(id: UUID(), request: capability, capability: selected,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 9)), expiresAt: context.deadline.instant, now: clock.now())
        let detector = InstalledAppDetection(clock: clock, readRecord: { _, _, _, _ in record }, currentLease: { _ in lease },
            observe: { _, _ in
                let subjects = [EvidenceSubjectID.device(device)]
                let readback = try DeviceQueryObservation(id: .init(UUID()), operation: context.operation, scope: context.scope,
                    generations: context.generations, observedAt: clock.now(), subjectIDs: subjects,
                    value: .installedApplications([]), evidence: .init(level: .independentlyObserved))
                return try DeviceObservation(result: .query(readback), observedSubjects: subjects, backendCode: nil, evidence: .readBackVerified)
            })
        return try await detector.detect(record.installedApplicationID, context: context, lease: lease)
    }

    func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            assertRedacted(failure, file: file, line: line)
        } catch {
            XCTFail("Expected a typed failure", file: file, line: line)
        }
    }

    func assertRedacted(_ value: Any, file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in ["PRIVATE-LIMIT-TEAM", "Private Membership", "example.private.limit", "PrivateLimitVersion",
                             context.scope.installationID.rawValue.uuidString, context.scope.deviceID!.rawValue.uuidString] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private actor LimitsConfiguration: ConfigurationPort {
    let saved: ConfigSnapshot
    let next: ConfigSnapshot?
    private var reads = 0

    init(_ saved: ConfigSnapshot, next: ConfigSnapshot? = nil) { self.saved = saved; self.next = next }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        reads += 1
        return reads > 1 ? next ?? saved : saved
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.userCancelled) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.userCancelled) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.userCancelled) }
}

private final class LimitsClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private actor LimitsPause {
    private var caller: CheckedContinuation<Void, Never>?
    private var witness: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation {
            caller = $0
            witness?.resume()
            witness = nil
        }
    }
    func waitForSuspension() async {
        guard caller == nil else { return }
        await withCheckedContinuation { witness = $0 }
    }
    func resume() {
        caller?.resume()
        caller = nil
    }
}
