@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0011Tests: XCTestCase {
    func testSameVersionNewBuildBindsTheExactReleaseToInstalledFullUpdate() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "2.0.0", build: "2")
        let small = try f.release("2.0.0", build: "2", order: 0)
        let newer = try f.release("2.0.0", build: "10", order: 1)
        let unsupported = try f.release("3.0.0", order: 2, minimumOS: "16.0")
        let input = try await f.catalog([unsupported, small, newer])
        let flow = f.flow(record, input: input)
        let lease = try f.lease()
        let offer = try await f.offer(flow, record: record, lease: lease)
        XCTAssertEqual(offer.command, .update)
        XCTAssertEqual(offer.release, newer)
        XCTAssertEqual(offer.presence, .present)
        XCTAssertNil(offer.reviewReason)
        let read = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { id, target in
            XCTAssertEqual(id, newer.id)
            XCTAssertEqual(target.context.scope, f.catalogScope)
            XCTAssertEqual(target, input.selection.target)
            return try newer.select(for: target, at: f.clock.now())
        }
        XCTAssertEqual(read.scope, record.scope)
        XCTAssertEqual(read.operation, f.context.operation)
        XCTAssertEqual(read.generations, f.context.generations)
        XCTAssertEqual(read.releaseID, newer.id)
        XCTAssertEqual(read.deadline, f.context.deadline)
        XCTAssertEqual(read.source, .remote(newer.artifactURL))
        XCTAssertEqual(read.expectedDigest, newer.contentDigest)
        XCTAssertEqual(read.expectedByteCount, newer.expectedByteCount)
        f.assertRedacted(offer)
        f.assertRedacted(read)
    }

    func testChangedVerifiedBuildCannotReuseAnUpdateOfferWhenRetainedBuildIsAbsent() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "2.0.0", build: nil)
        let release = try f.release("2.0.0", build: "10")
        let input = try await f.catalog([release])
        let build = UpdateFixtureCell<String>("2")
        let reached = UpdateFixtureCell(false)
        let lease = try f.lease()
        let flow = f.flow(record, input: input, observe: { _, _ in
            try await f.response(record, build: build.value)
        })
        let offer = try await f.offer(flow, record: record, lease: lease)
        XCTAssertEqual(offer.release, release)
        XCTAssertNil(offer.reviewReason)
        await build.replace("20")
        await f.expect(.staleGeneration) {
            _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { _, target in
                await reached.replace(true)
                return try release.select(for: target, at: f.clock.now())
            }
        }
        let wrote = await reached.value
        XCTAssertFalse(wrote)
    }

    func testDeviceBuildChangeDuringOwnerSelectionRequiresReconciliation() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "2.0.0", build: nil)
        let release = try f.release("2.0.0", build: "10")
        let input = try await f.catalog([release])
        let build = UpdateFixtureCell<String>("2")
        let lease = try f.lease()
        let flow = f.flow(record, input: input, observe: { _, _ in
            try await f.response(record, build: build.value)
        })
        let offer = try await f.offer(flow, record: record, lease: lease)
        await f.expect(.staleGeneration, certainty: .confirmed) {
            _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { _, target in
                let committed = try release.select(for: target, at: f.clock.now())
                await build.replace("20")
                return committed
            }
        }
    }

    func testHistoricalAndDowngradeChoicesRequireReviewOfExactRelease() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "2.0.0", build: "5")
        let lease = try f.lease()
        let cases: [(String, String?, UpdateDetectionAndUi.ReviewReason)] = [
            ("1.5.0", nil, .downgrade), ("private-release-history", nil, .historicalVersion),
            ("2.0.0", "opaque-build", .ambiguousBuild), ("2.0.0+metadata", "05", .equivalentVersion)
        ]
        for (version, build, expected) in cases {
            let release = try f.release(version, build: build)
            let input = try await f.catalog([release])
            let flow = f.flow(record, input: input)
            let offer = try await f.offer(flow, record: record, lease: lease)
            XCTAssertEqual(offer.reviewReason, expected)
            await f.expect(.userRejected) {
                _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease,
                    select: f.unexpectedSelection)
            }
            await f.expect(.staleGeneration) {
                _ = try await flow.prepareAcquisition(offer, choice: .reviewed(.init(UUID())), context: f.context, lease: lease,
                    select: f.unexpectedSelection)
            }
            let chosen = try await flow.prepareAcquisition(offer, choice: .reviewed(release.id), context: f.context, lease: lease) { _, target in
                try release.select(for: target, at: f.clock.now())
            }
            XCTAssertEqual(chosen.releaseID, release.id)
        }
    }

    func testSameReleaseAndMatchingLegacyLabelProduceNoOffer() async throws {
        let f = try UpdateFixture()
        for label in ["private-release-history", "2.0.0"] {
            let release = try f.release(label, build: "2")
            let input = try await f.catalog([release])
            for id in [release.id, nil] {
                let record = try f.record(version: label, build: "2", release: id)
                let flow = f.flow(record, input: input)
                let outcome = try await flow.inspect(f.binding(record), context: f.context)
                XCTAssertEqual(outcome, .current)
            }
        }
    }

    func testScopedBetaOverrideSelectsOnlyTheCompatibleTrackAndCanBeTurnedOff() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "1.0.0", build: nil)
        let stable = try f.release("2.0.0", order: 0)
        let alpha = try f.release("3.0.0-alpha", track: "alpha", order: 1)
        let nightly = try f.release("4.0.0-nightly", track: "nightly", order: 2)
        let known = [stable, alpha, nightly]
        let optedIn = try await f.catalog(known, globalBeta: true, sourceTrack: "alpha")
        let optedOut = try await f.catalog(known, globalBeta: true, sourceBeta: false, sourceTrack: "alpha")
        let alphaFlow = f.flow(record, input: optedIn)
        let optOutFlow = f.flow(record, input: optedOut)
        let on = try await f.offer(alphaFlow, record: record)
        let off = try await f.offer(optOutFlow, record: record)
        XCTAssertEqual(on.release, alpha)
        XCTAssertEqual(off.release, stable)
        XCTAssertEqual(off.presence, .unknown)
        await f.expect(.staleGeneration) {
            _ = try await alphaFlow.inspect(f.binding(record), context: f.context, selectedRelease: nightly.id)
        }
        let explicit = try await f.offer(alphaFlow, record: record, selected: stable.id)
        XCTAssertEqual(explicit.release, stable)
        XCTAssertEqual(explicit.reviewReason, .explicitRelease)
    }

    func testLegacyPledgeClaimLeavesSelectionInertAndNeverConfersAccess() async throws {
        let f = try UpdateFixture()
        let record = try f.record(version: "1.0.0")
        let release = try f.release("2.0.0")
        let normal = try await f.catalog([release])
        for pledged in [true, false] {
            let claim = try CatalogPledgeMetadata.LegacyClaim(isRequired: true, isPledged: pledged, isHidden: true,
                prefersCustomPledge: nil, amount: nil, currency: nil)
            let declared = try f.application(pledge: CatalogPledgeMetadata(isRequired: true, legacyClaim: claim))
            let input = UpdateDetectionAndUi.CatalogInput(application: declared, selection: normal.selection)
            let offer = try await f.offer(f.flow(record, input: input), record: record)
            XCTAssertTrue(offer.legacyPledgeRequired)
            XCTAssertEqual(offer.release, release)
            XCTAssertNil(offer.reviewReason)
        }
    }

    func testAbsentInactiveAndUntrackedRemainDistinctAndDoNotWrite() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let untracked = f.flow(nil, read: f.unexpectedRead)
        let absent = try await untracked.inspect(f.binding(record), context: f.context)
        XCTAssertEqual(absent, .unavailable(.untracked))
        let inactive = try f.record(activity: .inactive)
        let inactiveResult = try await f.flow(inactive, read: f.unexpectedRead).inspect(f.binding(inactive), context: f.context)
        XCTAssertEqual(inactiveResult, .unavailable(.inactive))
        let original = try f.release("3.0.0")
        let input = try await f.catalog([original])
        let lease = try f.lease()
        let missing = f.flow(record, input: input, observe: { _, _ in try f.response(nil) })
        let result = try await missing.inspect(f.binding(record), context: f.context, lease: lease)
        XCTAssertEqual(result, .unavailable(.absent))
        let unsourced = try f.record(source: false)
        let local = DeviceRequestContext(operation: f.context.operation, scope: unsourced.scope,
            generations: f.generations, deadline: f.context.deadline)
        let localOutcome = try await f.flow(unsourced, read: f.unexpectedRead).inspect(f.binding(unsourced), context: local)
        XCTAssertEqual(localOutcome, .unavailable(.noSource))
    }

    func testForeignOperationAndStaleInstalledRevisionAreRefused() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let release = try f.release("2.0.0")
        let input = try await f.catalog([release], operation: f.newOperation())
        let staleCatalog = f.flow(record, input: input)
        await f.expect(.staleGeneration) { _ = try await staleCatalog.inspect(f.binding(record), context: f.context) }
        let changed = try f.record(revision: 2)
        await f.expect(.staleGeneration) {
            _ = try await f.flow(changed, read: f.unexpectedRead).inspect(f.binding(record), context: f.context)
        }
    }

    func testNonIOSFeedCannotOfferAnInstalledUpdate() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let release = try f.release("2.0.0", platform: "tvos")
        let foreignPlatform = try await f.catalog([release], platform: "tvos")
        let flow = f.flow(record, input: foreignPlatform)
        await f.expect(.staleGeneration) { _ = try await flow.inspect(f.binding(record), context: f.context) }
    }

    func testCompatibleReleaseUnavailableAndRealPartialReadAreDistinguished() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let missing = f.flow(record, read: { _, _ in throw f.failure(.unavailable, scope: f.catalogScope) })
        let unavailable = try await missing.inspect(f.binding(record), context: f.context)
        XCTAssertEqual(unavailable, .unavailable(.noCompatibleRelease))
        let partial = f.flow(record, read: { _, _ in throw f.failure(.partialEffect, scope: f.catalogScope, certainty: .partial) })
        await f.expect(.partialEffect, certainty: .partial) {
            _ = try await partial.inspect(f.binding(record), context: f.context)
        }
        let cleanup = f.flow(record, read: { _, _ in throw f.failure(.persistenceFailure, scope: f.catalogScope, phase: .cleaning) })
        await f.expect(.persistenceFailure, phase: .cleaning) {
            _ = try await cleanup.inspect(f.binding(record), context: f.context)
        }
    }

    func testCancellationAndDeadlineDuringCatalogLoadPreventDelivery() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let input = try await f.catalog([f.release("2.0.0")])
        let cancelled = f.flow(record, read: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return input
        })
        await f.expect(.cancelled) {
            _ = try await Task { try await cancelled.inspect(f.binding(record), context: f.context) }.value
        }
        let timedOut = f.flow(record, read: { _, _ in
            f.clock.expire(at: f.context.deadline.instant)
            return input
        })
        await f.expect(.deadlineExceeded) { _ = try await timedOut.inspect(f.binding(record), context: f.context) }
    }

    func testAfterSelectionChangedInstalledRecordPreservesCommittedRecovery() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let changed = try f.record(revision: 2)
        let cell = UpdateFixtureCell(record)
        let release = try f.release("2.0.0")
        let input = try await f.catalog([release])
        let lease = try f.lease()
        let flow = f.flow(record, input: input, installedRead: { _, _, _, _ in await cell.value })
        let offer = try await f.offer(flow, record: record, lease: lease)
        await f.expect(.staleGeneration, certainty: .confirmed) {
            _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { _, target in
                let committed = try release.select(for: target, at: f.clock.now())
                await cell.replace(changed)
                return committed
            }
        }
        let current = await cell.value
        XCTAssertEqual(current, changed)
    }

    func testUncertainOrMismatchedOwnerSelectionNeverBecomesAnAcquisition() async throws {
        let f = try UpdateFixture()
        let record = try f.record()
        let release = try f.release("2.0.0")
        let input = try await f.catalog([release])
        let lease = try f.lease()
        let flow = f.flow(record, input: input)
        let offer = try await f.offer(flow, record: record, lease: lease)
        await f.expect(.unknownOutcome, certainty: .unknown) {
            _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { _, _ in
                throw f.failure(.unknownOutcome, scope: f.catalogScope, certainty: .unknown)
            }
        }
        await f.expect(.unknownOutcome, certainty: .unknown) {
            _ = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { _, target in
                let result = try release.select(for: target, at: f.clock.now())
                return try AcquisitionSpec(download: result.download, operation: result.operation, scope: result.scope,
                    generations: result.generations, source: result.source, expectedDigest: result.expectedDigest,
                    expectedByteCount: result.expectedByteCount, releaseID: .init(UUID()), deadline: result.deadline)
            }
        }
    }

    func testActualM09SelectionReopensAsHistoryAndTheUpdateGetsExactBytesAndScope() async throws {
        let storage = try ArtifactRepositoryFixture()
        defer { storage.cleanup() }
        let f = try UpdateFixture(installation: storage.installation)
        let schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        let store = try await f.open(storage, schema)
        let repository = try f.repository(store, storage, schema)
        let source = try await f.admit(in: repository)
        let query = try f.query(try XCTUnwrap(source.lastGood))
        let app = try await repository.application(f.sourceApp, context: query.context)
        let options = try await f.configuration()
        let selection = try await SourceReleaseSelection.prepare(query, application: try XCTUnwrap(app),
            configuration: options, target: f.target(query), clock: f.clock,
            readHistory: { try await repository.releaseHistory($0) })
        let input = UpdateDetectionAndUi.CatalogInput(application: try XCTUnwrap(app), selection: selection)
        let record = try f.record(version: "1.0.0")
        let flow = f.flow(record, input: input)
        let lease = try f.lease()
        let offer = try await f.offer(flow, record: record, lease: lease)
        XCTAssertEqual(offer.release.key.version.rawValue, "2.0.0")
        let spec = try await flow.prepareAcquisition(offer, choice: .recommended, context: f.context, lease: lease) { id, target in
            try await repository.select(id, target: target, expected: repository.revision(deadline: f.context.deadline), batchID: UUID())
        }
        XCTAssertEqual(spec.scope, f.context.scope)
        XCTAssertEqual(spec.releaseID, offer.release.id)
        XCTAssertEqual(spec.expectedByteCount, 8)
        try await store.close()
        let reopened = try await f.open(storage, schema)
        let current = try f.repository(reopened, storage, schema)
        let history = try await current.historicalSelection(operation: f.context.operation, deadline: f.context.deadline)
        XCTAssertEqual(history, selection.proposedRelease)
        try await reopened.close()
    }
}

private struct UpdateFixture: Sendable {
    let sourceApp: SourceApplicationKey
    let appID = SourceAppID(rawValue: UUID())
    let installedID = InstalledAppID(rawValue: UUID())
    let key: InstalledApplicationKey
    let context: DeviceRequestContext
    let catalogScope: Scope
    let localScope: Scope
    let leaseID = UUID()
    let qualificationID = UUID()
    let revision: CatalogRevision
    let clock = UpdateClock()
    let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
    let installedAt = Date(timeIntervalSince1970: 1_798_448_000)

    init(installation: InstallationID = .init(UUID())) throws {
        let source = SourceID(UUID())
        sourceApp = SourceApplicationKey(sourceID: source, originalBundleID: .init("example.private-update.original"))
        key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init("example.private-update.effective"))
        let installedScope = try Scope(installationID: installation, deviceID: key.deviceID, appID: .installed(key), sourceID: source)
        catalogScope = try Scope(installationID: installation, deviceID: key.deviceID, appID: .catalog(sourceApp), sourceID: source)
        localScope = try Scope(installationID: installation, deviceID: key.deviceID, appID: .installed(key))
        context = DeviceRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: installedScope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 20_000_000_000)))
        revision = try CatalogRevision(sourceID: source, revision: 1, sourceGeneration: .init(rawValue: 1),
                                       corpusDigest: .init(bytes: Data(repeating: 51, count: 32)))
    }

    func newOperation() -> OperationIdentity {
        .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }

    func record(version: String = "1.0.0", build: String? = nil, release: ReleaseID? = nil, revision: UInt64 = 1,
                activity: InstalledApplicationActivity = .active, source: Bool = true) throws -> InstalledApplicationRecord {
        let scope = source ? context.scope : localScope
        return try InstalledApplicationRecord(installedApplicationID: installedID, key: key, revision: .init(rawValue: revision),
            scope: scope, mainBundlePath: .init(rawValue: "Payload/PrivateUpdate.app"),
            originalMainBundleID: sourceApp.originalBundleID, extensions: [], releaseID: release,
            profileBindings: [], version: version, build: build, installedAt: installedAt,
            activity: activity, evidence: .init(level: .independentlyObserved))
    }

    func binding(_ record: InstalledApplicationRecord) -> InstalledApplicationRevisionBinding {
        .init(installedApplicationID: record.installedApplicationID, key: record.key, revision: record.revision)
    }

    func application(pledge: CatalogPledgeMetadata? = nil) throws -> SourceApplication {
        try .init(id: appID, key: sourceApp, revision: revision, name: CatalogText("Private Update Application"), pledge: pledge ?? CatalogPledgeMetadata())
    }

    func release(_ version: String, build: String? = nil, track: String = "stable", order: UInt32 = 0,
                 minimumOS: String? = nil, platform: String = "ios") throws -> ReleaseDescriptor {
        try .init(id: .init(UUID()), sourceAppID: appID, sourceApplication: sourceApp, track: .init(track),
            version: .init(version), build: build.map { .init($0) }, platform: .init(platform),
            descriptorDigest: .init(digest: revision.corpusDigest), catalogRevision: revision,
            artifactURL: XCTUnwrap(URL(string: "https://assets.example/private-update.ipa")),
            contentDigest: .init(digest: revision.corpusDigest), expectedByteCount: 8,
            operatingSystems: .init(minimum: minimumOS.map { try CatalogOSVersion($0) }, maximum: nil), feedOrder: order)
    }

    func query(_ current: CatalogRevision? = nil, operation: OperationIdentity? = nil, platform: String = "ios") throws -> ReleaseQuery {
        let selected = current ?? revision
        return try ReleaseQuery(sourceApplication: sourceApp, targetOS: CatalogOSVersion("15.0"), platform: .init(platform),
            catalogRevision: selected, context: .init(operation: operation ?? context.operation, scope: catalogScope,
                generations: generations, sourceGeneration: selected.sourceGeneration, deadline: context.deadline))
    }

    func target(_ query: ReleaseQuery) throws -> TargetCompatibility {
        try .init(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS, platform: query.platform,
            catalogRevision: query.catalogRevision, context: query.context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: query.catalogRevision.corpusDigest)))
    }

    func catalog(_ releases: [ReleaseDescriptor], globalBeta: Bool = false, sourceBeta: Bool? = nil,
                 sourceTrack: String? = nil, operation: OperationIdentity? = nil, platform: String = "ios") async throws -> UpdateDetectionAndUi.CatalogInput {
        let query = try self.query(operation: operation, platform: platform)
        let app = try application()
        let settings = try await configuration(globalBeta: globalBeta, sourceBeta: sourceBeta, sourceTrack: sourceTrack)
        let selection = try await SourceReleaseSelection.prepare(query, application: app, configuration: settings,
            target: target(query), clock: clock, readHistory: { _ in releases })
        return .init(application: app, selection: selection)
    }

    func configuration(globalBeta: Bool = false, sourceBeta: Bool? = nil,
                       sourceTrack: String? = nil) async throws -> M09ResolvedSourceConfiguration {
        let global = try SettingScope(identity: Scope(installationID: context.scope.installationID))
        let source = try SettingScope(identity: Scope(installationID: context.scope.installationID, sourceID: sourceApp.sourceID))
        func setting(_ rawID: String, _ value: SettingValue, _ scope: SettingScope) throws -> ConfigurationSetting {
            try .init(identity: .init(id: SettingID(rawID), scope: scope), value: value, businessOwner: .sourcesAndCatalog)
        }
        let globalSnapshot = try ConfigSnapshot(id: .init(scope: global.identity, schemaVersion: 1, revision: .init(rawValue: 1)),
            scope: global, settings: [setting(M09Settings.set038, .init(boolean: globalBeta), global)])
        var overrides: [ConfigurationSetting] = []
        if let sourceBeta { overrides.append(try setting(M09Settings.set038, .init(boolean: sourceBeta), source)) }
        if let sourceTrack { overrides.append(try setting(M09Settings.set079, .init(string: sourceTrack), source)) }
        let sourceSnapshot = try ConfigSnapshot(id: .init(scope: source.identity, schemaVersion: 1, revision: .init(rawValue: 2)),
            scope: source, settings: overrides)
        let port = UpdateConfiguration(snapshots: [global: globalSnapshot, source: sourceSnapshot], schema: try M09Settings.configurationSchema())
        let g = try await M09Settings.loadGlobalConfiguration(from: port, expectedScope: global, expectedRevision: globalSnapshot.revision)
        let s = try await M09Settings.loadSourceOverrides(from: port, expectedScope: source, expectedRevision: sourceSnapshot.revision)
        return try .init(global: g, source: s)
    }

    func fence() -> ConfigurationGenerationFenceCoordinator {
        ConfigurationGenerationFenceCoordinator(initial: [context.scope: generations, catalogScope: generations,
                                                          localScope: generations], clock: clock)
    }

    func lease() throws -> DeviceLease {
        let service = DeviceServiceID("com.apple.mobile.installation_proxy")
        let capabilityKey = try CapabilityKey(backend: .init(identifier: "fixture", revision: "synthetic-update"),
            artifactDigest: revision.corpusDigest, osBuild: "fixture-os", deviceFamily: "fixture-device",
            protocolKind: .lockdown, route: .usb, service: service, featureVariant: "readback")
        let request = try CapabilityRequest(target: key.deviceID, capability: .installedAppQuery, key: capabilityKey, context: context)
        let capability = try CapabilitySnapshot(target: key.deviceID, capability: .installedAppQuery, key: capabilityKey,
            status: .qualified(.init(rawValue: qualificationID)), generations: generations, observedAt: clock.now(), expiresAt: context.deadline.instant)
        return try DeviceLease(id: leaseID, request: request, capability: capability,
            serviceGeneration: .init(serviceID: service, generation: .init(rawValue: 1)),
            expiresAt: context.deadline.instant, now: clock.now())
    }

    func response(_ record: InstalledApplicationRecord?, build: String? = nil) throws -> DeviceObservation {
        let apps = try record.map { [try InstalledApplicationSnapshot(key: key, version: $0.version, build: build ?? $0.build,
                                                                       evidence: .init(level: .independentlyObserved))] } ?? []
        let subjects: [EvidenceSubjectID] = [.device(key.deviceID)] + apps.map { .installedApplication($0.key) }
        let readback = try DeviceQueryObservation(id: .init(UUID()), operation: context.operation, scope: context.scope,
            generations: generations, observedAt: clock.now(), subjectIDs: subjects, value: .installedApplications(apps),
            evidence: .init(level: .independentlyObserved))
        return try DeviceObservation(result: .query(readback), observedSubjects: subjects, backendCode: nil, evidence: .readBackVerified)
    }

    func flow(_ record: InstalledApplicationRecord?, input: UpdateDetectionAndUi.CatalogInput? = nil,
              read: UpdateDetectionAndUi.ReadCatalog? = nil, installedRead: InstalledAppDetection.ReadRecord? = nil,
              observe: InstalledAppDetection.Observe? = nil) -> UpdateDetectionAndUi {
        let detector = InstalledAppDetection(clock: clock, readRecord: installedRead ?? { _, _, _, _ in record },
            currentLease: { _ in try lease() },
            observe: observe ?? { _, _ in try response(record) })
        return UpdateDetectionAndUi(detector: detector, generations: fence(), clock: clock, readCatalog: read ?? { _, _ in input })
    }

    func offer(_ flow: UpdateDetectionAndUi, record: InstalledApplicationRecord, lease: DeviceLease? = nil,
               selected: ReleaseID? = nil) async throws -> UpdateDetectionAndUi.Offer {
        let result = try await flow.inspect(binding(record), context: context, lease: lease, selectedRelease: selected)
        guard case .offer(let offer) = result else { throw CocoaError(.validationMissingMandatoryProperty) }
        return offer
    }

    func unexpectedRead(_: SourceApplicationKey, _: DeviceRequestContext) async throws -> UpdateDetectionAndUi.CatalogInput? {
        XCTFail("Untracked or stale slot reached the catalog reader")
        return nil
    }

    func unexpectedSelection(_: ReleaseID, _: TargetCompatibility) async throws -> AcquisitionSpec {
        XCTFail("Rejected offer reached the selection writer")
        throw CocoaError(.fileWriteUnknown)
    }

    func failure(_ code: FailureCode, scope: Scope, certainty: EffectCertainty = .unavailable,
                 phase: FailurePhase = .observing) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: phase,
            retry: certainty == .unknown || certainty == .partial ? .afterReconciliation : .safeRead,
            effectCertainty: certainty, recoveryAction: certainty == .unknown || certainty == .partial ? .reconcileEffect : .retrySafeRead),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: scope)
    }

    func expect(_ code: FailureCode, certainty: EffectCertainty? = nil, phase: FailurePhase? = nil,
                file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let certainty { XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line) }
            if let phase { XCTAssertEqual(failure.phase, phase, file: file, line: line) }
            assertRedacted(failure, file: file, line: line)
        } catch {
            XCTFail("Expected typed failure, got \(error)", file: file, line: line)
        }
    }

    func assertRedacted(_ value: Any, file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in ["private-update", "private-release", context.scope.installationID.rawValue.uuidString,
                             sourceApp.sourceID.rawValue.uuidString, key.deviceID.rawValue.uuidString] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }

    func open(_ storage: ArtifactRepositoryFixture, _ schema: StoreSchema) async throws -> PrivateStore {
        let store = PrivateStore(rootURL: storage.root, installationID: storage.installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func repository(_ store: PrivateStore, _ storage: ArtifactRepositoryFixture, _ schema: StoreSchema) throws -> CatalogRepository {
        let global = try Scope(installationID: storage.installation)
        let generations = ConfigurationGenerationFenceCoordinator(initial: [global: .init(), catalogScope: self.generations], clock: clock)
        return try CatalogRepository(store: store, schema: schema, installationID: storage.installation,
            artifacts: ArtifactsRepository(store: store, schema: schema, files: storage.files, rootID: storage.rootID, clock: clock),
            clock: clock, generations: generations)
    }

    func admit(in repository: CatalogRepository) async throws -> CatalogSourceRecord {
        let scope = try Scope(installationID: context.scope.installationID)
        let request = CatalogRequestContext(operation: newOperation(), scope: scope, generations: .init(),
            sourceGeneration: .init(rawValue: 1), deadline: context.deadline)
        let input = try SourceInput(url: XCTUnwrap(URL(string: "https://catalog.example/private-update")), context: request)
        let data = Data("""
            {"name":"Fixture","apps":[{"name":"App","bundleIdentifier":"\(sourceApp.originalBundleID.rawValue)",
              "developerName":"Fixture development","localizedDescription":"Example","iconURL":"https://assets.example/icon.png",
              "versions":[{"version":"3.0.0","date":"2025-01-03","size":12,"downloadURL":"https://assets.example/New.ipa","minOSVersion":"17.0"},
                          {"version":"2.0.0","date":"2025-01-01","size":8,"downloadURL":"https://assets.example/Fallback.ipa"}]}]}
            """.utf8)
        let workflow = SourceAddValidation(installation: scope.installationID, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in SourceFeedResponse(data: data, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let proposal = try await workflow.preview(input, policy: FetchPolicy(context: request, expectedRevision: 0), sourceID: sourceApp.sourceID)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: .metadataAndReleaseSelection,
            context: request, expiresAt: context.deadline)
        let receipt = try await workflow.add(proposal, consent: consent, batchID: UUID())
        XCTAssertEqual(receipt.admittedSourceID, sourceApp.sourceID)
        let read = try await repository.source(sourceApp.sourceID, deadline: context.deadline)
        return try XCTUnwrap(read)
    }
}

private struct UpdateConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let snapshot = snapshots[scope], schema.validateSnapshot(snapshot).isEmpty else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw CocoaError(.fileWriteUnknown) }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw CocoaError(.fileWriteUnknown) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw CocoaError(.fileWriteUnknown) }
}

private final class UpdateClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func expire(at deadline: MonotonicInstant) { lock.withLock { instant = deadline } }
}

private actor UpdateFixtureCell<Value: Sendable> {
    private(set) var value: Value
    init(_ initial: Value) { value = initial }
    func replace(_ replacement: Value) { value = replacement }
}
