@_spi(ProviderRegistryTransfer) import ByStoreDomain
@_spi(ProviderRegistryTransfer) @testable import ByStoreInfrastructure
@_spi(ProviderRegistryTransfer) @testable import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTANI0009Tests: XCTestCase {
    func testRefreshKeepsSavedRegistryAndMergesOnlyTheCandidateForReview() async throws {
        let fixture = try RegistryFixture()
        let outcome = try await fixture.owner.refresh(.manual, expected: fixture.original.id,
            operation: fixture.operation(1), deadline: fixture.deadline)
        guard case .observed(let refreshed) = outcome else { return XCTFail("Expected a candidate") }
        let candidate = try XCTUnwrap(refreshed.lastGood)
        XCTAssertEqual(refreshed.savedRows, fixture.original.providerRegistry)
        XCTAssertEqual(candidate.registryID, fixture.original.id)
        XCTAssertEqual(candidate.rows.entries.map(\.name), ["New A", "New C", "New D"])
        XCTAssertEqual(candidate.rows.entries.map(\.isHidden), [true, false, false])
        XCTAssertEqual(candidate.rows.entries.first?.id, fixture.original.providerRegistry?.entries[0].id)
        XCTAssertEqual(candidate.rows.entries[1].id, fixture.original.providerRegistry?.entries[2].id)
        XCTAssertFalse(String(reflecting: refreshed).contains("private-query-sentinel"))

        let plan = try await fixture.owner.previewAdoption(candidate, context: fixture.context(operation: 2), deadline: fixture.deadline)
        XCTAssertEqual(plan.baseSnapshotID, fixture.original.id)
        XCTAssertEqual(plan.providerRegistryCandidate, candidate.rows)
        XCTAssertEqual(plan.validation.effects, [.applyLive])
        XCTAssertEqual(plan.validation.transitions, [.none])
        XCTAssertFalse(plan.requiresExplicitAuthorization)
        XCTAssertFalse(plan.isAuthorized)
        let saved = await fixture.configuration.snapshot(fixture.original.scope)
        XCTAssertEqual(saved, fixture.original)

        await fixture.reader.set(Data(#"[{"address":"https://malformed.example/"}]"#.utf8))
        let failure = try await fixture.owner.refresh(.manual, expected: fixture.original.id,
            operation: fixture.operation(3), deadline: fixture.deadline)
        guard case .observed(let failed) = failure, case .failed(let reason) = failed.refresh else {
            return XCTFail("Malformed rows require a failed observation")
        }
        XCTAssertEqual(reason.code, .invalidInput)
        XCTAssertEqual(failed.lastGood, candidate)
        XCTAssertEqual(failed.savedRows, fixture.original.providerRegistry)

        await fixture.reader.set(Data("[]".utf8))
        let empty = try await fixture.owner.refresh(.manual, expected: fixture.original.id,
            operation: fixture.operation(4), deadline: fixture.deadline)
        guard case .observed(let result) = empty else { return XCTFail("An empty list is a valid candidate") }
        XCTAssertEqual(result.refresh, .refreshed)
        XCTAssertEqual(result.lastGood?.rows, .empty)
    }

    func testOfflineAndStaleScopesPreventFetchingOrActivityWrites() async throws {
        let fixture = try RegistryFixture(offline: true)
        for trigger in [ProviderRegistrySyncTrigger.manual, .daily, .providerFailure] {
            let value = try await fixture.owner.refresh(trigger, expected: fixture.original.id,
                operation: fixture.operation(1), deadline: fixture.deadline)
            guard case .offline(let observation) = value else { return XCTFail("Expected saved offline rows") }
            XCTAssertEqual(observation.savedID, fixture.original.id)
            XCTAssertEqual(observation.savedRows, fixture.original.providerRegistry)
            XCTAssertEqual(observation.refresh, .offline)
            XCTAssertNil(observation.lastGood)
        }
        let foreign = try fixture.snapshot(revision: 1, offline: true, installation: InstallationID(rawValue: id(50)))
        await expect(.staleGeneration) {
            try await fixture.owner.refresh(.manual, expected: foreign.id,
                operation: fixture.operation(2), deadline: fixture.deadline)
        }
        await expect(.deadlineExceeded) {
            try await fixture.owner.refresh(.manual, expected: fixture.original.id, operation: fixture.operation(3),
                deadline: MonotonicDeadline(instant: fixture.monotonic.now()))
        }
        await assertCounts(fixture, network: 0, persistence: 0)
    }

    func testDailyAndFailureSchedulesHaveIndependentExactBoundaries() async throws {
        let fixture = try RegistryFixture()
        let initialTime = fixture.wall.now()
        let daily = try await fixture.owner.refresh(.daily, expected: fixture.original.id,
            operation: fixture.operation(1), deadline: fixture.deadline)
        guard case .observed(let result) = daily else { return XCTFail("Initial daily refresh must run") }
        XCTAssertEqual(result.refresh, .refreshed)
        var snapshot = await fixture.activity.current
        XCTAssertEqual(snapshot.state.lastDailySyncTimestamp, initialTime.timeIntervalSince1970)
        XCTAssertTrue(snapshot.state.lastDailySyncSuccess)
        XCTAssertEqual(snapshot.state.importedFileName, "private-fixture-catalog.json")

        fixture.wall.set(initialTime.addingTimeInterval(86_399))
        let beforeDay = try await fixture.owner.refresh(.daily, expected: fixture.original.id,
            operation: fixture.operation(2), deadline: fixture.deadline)
        XCTAssertEqual(beforeDay, .notDue)
        fixture.wall.set(initialTime.addingTimeInterval(86_400))
        await fixture.reader.set(Data("malformed fixture".utf8))
        _ = try await fixture.owner.refresh(.daily, expected: fixture.original.id,
            operation: fixture.operation(3), deadline: fixture.deadline)
        snapshot = await fixture.activity.current
        XCTAssertEqual(snapshot.state.lastDailySyncTimestamp, initialTime.timeIntervalSince1970)
        XCTAssertFalse(snapshot.state.lastDailySyncSuccess)

        let beforeFailure = fixture.wall.now()
        await fixture.reader.set(Data("[]".utf8))
        _ = try await fixture.owner.refresh(.providerFailure, expected: fixture.original.id,
            operation: fixture.operation(4), deadline: fixture.deadline)
        fixture.wall.set(beforeFailure.addingTimeInterval(899))
        let early = try await fixture.owner.refresh(.providerFailure, expected: fixture.original.id,
            operation: fixture.operation(5), deadline: fixture.deadline)
        XCTAssertEqual(early, .notDue)
        fixture.wall.set(beforeFailure.addingTimeInterval(900))
        _ = try await fixture.owner.refresh(.providerFailure, expected: fixture.original.id,
            operation: fixture.operation(6), deadline: fixture.deadline)
        snapshot = await fixture.activity.current
        XCTAssertEqual(snapshot.state.lastFailureSyncTimestamp, beforeFailure.addingTimeInterval(900).timeIntervalSince1970)
        XCTAssertFalse(snapshot.state.lastDailySyncSuccess)
        await assertCounts(fixture, network: 4, persistence: 4)
    }

    func testUnknownAttemptStampPreventsFetchAndSubsequentScheduledReplay() async throws {
        let fixture = try RegistryFixture()
        let noOriginalWrite = try await fixture.owner.reconcileActivity(deadline: fixture.deadline)
        XCTAssertNil(noOriginalWrite)
        await fixture.activity.failNext()
        for attempt in 1...2 {
            await expect(.unknownOutcome, redacting: "private-backend-registry-sentinel") {
                try await fixture.owner.refresh(.providerFailure, expected: fixture.original.id,
                    operation: fixture.operation(UInt8(attempt)), deadline: fixture.deadline)
            }
        }
        await assertCounts(fixture, network: 0, persistence: 1)
        let unresolved = try await fixture.owner.reconcileActivity(deadline: fixture.deadline)
        XCTAssertEqual(unresolved, .unresolved)
        await fixture.activity.confirmNoCommit()
        let rejected = try await fixture.owner.reconcileActivity(deadline: fixture.deadline)
        XCTAssertEqual(rejected, .notCommitted)
        await assertCounts(fixture, network: 0, persistence: 1)
        _ = try await fixture.owner.refresh(.providerFailure, expected: fixture.original.id,
            operation: fixture.operation(3), deadline: fixture.deadline)
        await assertCounts(fixture, network: 1, persistence: 2)
    }

    func testNewSavedRevisionAndCancellationSupersedeSuspendedReads() async throws {
        let fixture = try RegistryFixture()
        let gate = RegistryGate()
        await fixture.reader.pause(at: gate)
        let suspended = Task {
            try await fixture.owner.refresh(.manual, expected: fixture.original.id,
                operation: fixture.operation(1), deadline: fixture.deadline)
        }
        await gate.wait()
        let duplicate = try await fixture.owner.refresh(.manual, expected: fixture.original.id,
            operation: fixture.operation(2), deadline: fixture.deadline)
        XCTAssertEqual(duplicate, .inFlight)
        let changed = try fixture.snapshot(revision: 2, offline: false)
        await fixture.configuration.set(changed)
        await gate.open()
        await expect(.staleGeneration) { try await suspended.value }

        let cancelGate = RegistryGate()
        await fixture.reader.pause(at: cancelGate)
        let cancelled = Task {
            try await fixture.owner.refresh(.manual, expected: changed.id,
                operation: fixture.operation(3), deadline: fixture.deadline)
        }
        await cancelGate.wait()
        cancelled.cancel()
        await cancelGate.open()
        await expect(.cancelled) { try await cancelled.value }
        await assertCounts(fixture, network: 2, persistence: 0)
    }

    func testHTTPSReaderChecksActualByteLimitStatusAndRedactsPrivateURL() async throws {
        let clock = RegistryMonotonic()
        let reader = ProviderRegistryClient(clock: clock) {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RegistryURLProtocol.self]
            return config
        }
        let deadline = try MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: clock)
        let visible = try await reader.readList(at: ProviderRegistryEndpoint("https://registry-fixture.example/list"),
                                                deadline: deadline)
        XCTAssertEqual(visible, Data("[]".utf8))
        let exact = try await reader.readList(at: ProviderRegistryEndpoint("https://registry-fixture.example/body-exact"),
                                              deadline: deadline)
        XCTAssertEqual(UInt64(exact.count), ConfigurationArtifactReadRequest.maximumCandidateBytes)
        for (route, code) in [("bad-status", FailureCode.backendFailure), ("header-over", .invalidInput), ("body-over", .invalidInput)] {
            await expect(code, redacting: "private-network-key") {
                try await reader.readList(at: ProviderRegistryEndpoint("https://registry-fixture.example/\(route)?private-network-key"),
                                          deadline: deadline)
            }
        }
        await expect(.invalidInput) {
            try await reader.readList(at: ProviderRegistryEndpoint("wss://registry-fixture.example/list"), deadline: deadline)
        }
    }

    func testRedirectsRemainAnonymousHTTPSAndStopAtTheApprovedLimit() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let source = try XCTUnwrap(URL(string: "https://registry-fixture.example/list"))
        let secure = try XCTUnwrap(URL(string: "https://redirect-registry-fixture.example/list"))
        let insecure = try XCTUnwrap(URL(string: "http://registry-fixture.example/list"))
        let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 302, httpVersion: "HTTP/1.1",
                                                    headerFields: nil))
        let task = session.dataTask(with: source)
        let delegate = RegistryRedirects()
        func redirect(to url: URL) async -> URLRequest? {
            var request = URLRequest(url: url)
            request.setValue("private-proposed-credential", forHTTPHeaderField: "Authorization")
            request.setValue("private-proposed-cookie", forHTTPHeaderField: "Cookie")
            return await withCheckedContinuation { continuation in
                delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                    newRequest: request, completionHandler: { continuation.resume(returning: $0) })
            }
        }
        let downgrade = await redirect(to: insecure)
        XCTAssertNil(downgrade)
        for _ in 0..<5 {
            let response = await redirect(to: secure)
            let accepted = try XCTUnwrap(response)
            XCTAssertEqual(accepted.url, secure)
            XCTAssertEqual(accepted.httpMethod, "GET")
            XCTAssertNil(accepted.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(accepted.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(accepted.value(forHTTPHeaderField: "Accept"), "application/json")
        }
        let exhausted = await redirect(to: secure)
        XCTAssertNil(exhausted)
    }

    func testOrdinaryExportIsCompleteCompatibleAndDoesNotGrantProviderAuthority() async throws {
        let stack = try RegistryFixture()
        let input = Data(#"{"oda":"private-adi-sentinel","servers":[{"name":"Public A","address":"https://a.example/v3?region=eu","isHidden":true,"authorization":"private-token-sentinel"},{"name":"Public B","address":"https://b.example/"}]}"#.utf8)
        let parsed = try ProviderSettings.importRegistryJSON(input).snapshot
        let exported = try ProviderSettings.ordinaryRegistryExport(parsed)
        let reference = try JSONDecoder().decode(SideStoreCatalog.self, from: exported.bytes)
        XCTAssertEqual(reference.servers, [
            .init(name: "Public A", address: "https://a.example/v3?region=eu"),
            .init(name: "Public B", address: "https://b.example/")
        ])
        XCTAssertEqual(try ProviderSettings.importRegistryJSON(exported.bytes).snapshot, parsed)
        XCTAssertEqual(try ProviderSettings.ordinaryRegistryExport(parsed), exported)
        let text = try XCTUnwrap(String(data: exported.bytes, encoding: .utf8))
        for sentinel in ["private-adi-sentinel", "private-token-sentinel", "authorization"] {
            XCTAssertFalse(text.contains(sentinel))
        }
        XCTAssertFalse(String(reflecting: exported).contains("a.example"))
        await assertCounts(stack, network: 0, persistence: 0)
    }

    func testPrivateRowRejectsWholeOrdinaryExportAndEmbeddedAuthenticationRejectsBothPaths() async throws {
        let stack = try RegistryFixture(offline: true)
        await expect(.userRejected, redacting: "private-query-sentinel") {
            try await stack.owner.exportRegistry(expected: stack.original.id, deadline: stack.deadline)
        }
        for endpoint in ["https://127.0.0.1/", "https://10.2.3.4/v3", "https://[fd00::1]/", "https://anisette.internal/"] {
            let entries = try ProviderRegistrySnapshot(entries: [
                ProviderRegistryEntry(id: id(3), name: "Public", endpoint: ProviderRegistryEndpoint("https://public.example/")),
                ProviderRegistryEntry(id: id(4), name: "Private", endpoint: ProviderRegistryEndpoint(endpoint), isHidden: true)
            ])
            XCTAssertThrowsError(try ProviderSettings.ordinaryRegistryExport(entries)) {
                XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
                XCTAssertFalse(String(reflecting: $0).contains(endpoint))
            }
            let protected = try ProviderSettings.protectedRegistryExport(entries)
            XCTAssertEqual(try ProviderSettings.importRegistryJSON(protected.bytes).snapshot.entries.map(\.endpoint),
                           entries.entries.map(\.endpoint))
        }
        for endpoint in [
            "https://a.example/?api_key=private-token-sentinel",
            "https://a.example/?%61uthorization=private-token-sentinel",
            "https://a.example/token/private-token-sentinel",
            "https://a.example/?custom=Bearer%20private-token-sentinel"
        ] {
            let rows = try ProviderRegistrySnapshot(entries: [
                ProviderRegistryEntry(id: id(3), name: "Credentials", endpoint: ProviderRegistryEndpoint(endpoint))
            ])
            for action: () throws -> Void in [
                { _ = try ProviderSettings.ordinaryRegistryExport(rows) },
                { _ = try ProviderSettings.protectedRegistryExport(rows) }
            ] {
                XCTAssertThrowsError(try action()) {
                    XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
                    XCTAssertFalse(String(reflecting: $0).contains("private-token-sentinel"))
                }
            }
        }
        await assertCounts(stack, network: 0, persistence: 0)
    }

    func testOnlyExactEncryptedProtectedRegistryPurposeCanIssueARecipientLease() throws {
        let fixture = try RegistryFixture()
        for purpose in ProtectedValuePurpose.allCases {
            for format in ExportProtection.Format.allCases {
                for destination in ExportProtection.Destination.allCases {
                    let protection = ExportProtection(owner: .anisette, purpose: purpose, recipientID: id(10),
                        destination: destination, format: format, mode: .encrypted, explicitConsent: true,
                        requiresPassphrase: false, passphrase: nil)
                    let attempt = {
                        try protection.validate(operation: fixture.operation(1), scope: fixture.original.scope.identity,
                                            generations: ContextGenerations(), at: fixture.monotonic.now())
                    }
                    if purpose == .providerRegistryExport, format == .providerRegistry, destination != .helperTransfer {
                        XCTAssertNoThrow(try attempt())
                    } else {
                        XCTAssertThrowsError(try attempt()) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
                    }
                }
            }
        }
    }

    func testRetainedOriginalActivityAndExactUnknownOutcomesSurviveReopen() async throws {
        let fixture = try DurableRegistryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let base = try await fixture.configuration.snapshot(fixture.scope)
        let initial = try await fixture.activity.registrySyncSnapshot(installationID: fixture.installation)
        XCTAssertEqual(initial.revision, 0)
        let bytes = Data(#"{"oda":"raw-private-sentinel","servers":[{"name":"Imported","address":"https://imported.example/","isHidden":true},{"name":"Imported","address":"https://imported.example/","isHidden":true}]}"#.utf8)
        let source = fixture.root.appendingPathComponent("private-retained-fixture.json")
        try bytes.write(to: source)
        let selection = fixture.operation(1)
        let artifact = try await fixture.files.retainSelectedFile(source, operation: selection, deadline: fixture.deadline)
        let preview = try await fixture.owner.previewFileImport(artifact, fileName: source.lastPathComponent,
            expected: base.id, context: fixture.context(snapshot: base, operation: selection), operation: selection,
            deadline: fixture.deadline)
        XCTAssertEqual(preview.providerRegistryCandidate?.entries.map(\.name), ["Imported"])
        XCTAssertEqual(preview.importCandidate?.coalescedRegistryRows, 1)
        let beforeCommit = try await fixture.configuration.selectedProviderRegistryFile(fixture.scope)
        XCTAssertNil(beforeCommit)
        await expect(.userRejected) { try await fixture.configuration.commit(preview) }
        let importPlan = try fixture.authorize(preview, operation: selection)
        try FileManager.default.removeItem(at: source)
        await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
        await expect(.persistenceFailure) { try await fixture.configuration.commit(importPlan) }
        let rolledBack = try await fixture.configuration.snapshot(fixture.scope)
        let activityRolledBack = try await fixture.activity.registrySyncSnapshot(installationID: fixture.installation)
        XCTAssertEqual(rolledBack, base)
        XCTAssertEqual(activityRolledBack, initial)
        await fixture.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { try await fixture.configuration.commit(importPlan) }
        try await fixture.store.close()

        let reopened = try fixture.reopen()
        let committed = try await reopened.configuration.commit(importPlan)
        XCTAssertEqual(committed.id, importPlan.proposedSnapshotID)
        let observedOriginal = try await reopened.configuration.selectedProviderRegistryFile(fixture.scope)
        let original = try XCTUnwrap(observedOriginal)
        XCTAssertEqual(original.operation, selection)
        XCTAssertEqual(original.artifact, artifact)
        XCTAssertEqual(original.registryFileName, source.lastPathComponent)
        let retainedBytes = try await reopened.files.readRetainedOriginal(original, deadline: fixture.deadline)
        XCTAssertEqual(retainedBytes, bytes)
        let ordinary = try await reopened.owner.exportImportedRegistry(
            expected: committed.id, reader: reopened.files, deadline: fixture.deadline
        )
        XCTAssertFalse(String(decoding: ordinary.bytes, as: UTF8.self).contains("raw-private-sentinel"))
        XCTAssertEqual(try ProviderSettings.importRegistryJSON(ordinary.bytes).snapshot.entries.map(\.isHidden), [true])

        let activity = try await reopened.activity.registrySyncSnapshot(installationID: fixture.installation)
        XCTAssertEqual(activity.revision, 1)
        XCTAssertEqual(activity.state.importedFileName, source.lastPathComponent)
        let next = try ProviderOwnerState(importedFileName: activity.state.importedFileName,
            lastDailySyncTimestamp: 12, lastDailySyncSuccess: true, lastFailureSyncTimestamp: 13, now: Date())
        let write = fixture.operation(2)
        await reopened.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) {
            try await reopened.activity.persistRegistrySyncState(next, replacing: activity, operation: write, deadline: fixture.deadline)
        }
        try await reopened.store.close()
        let third = try fixture.reopen()
        let exact = try await third.activity.reconcileRegistrySyncState(next, replacing: activity,
            operation: write, deadline: fixture.deadline)
        guard case .committed(let current) = exact else { return XCTFail("Expected exact durable readback") }
        XCTAssertEqual(current.revision, 2)
        XCTAssertEqual(current.state, next)
        let wrongAttempt = try await third.activity.reconcileRegistrySyncState(next, replacing: activity,
            operation: fixture.operation(3), deadline: fixture.deadline)
        XCTAssertEqual(wrongAttempt, .unresolved)
        let selected = try await third.configuration.selectedProviderRegistryFile(fixture.scope)
        XCTAssertEqual(selected, original)
        let edit = fixture.operation(4)
        let currentRows = try ProviderSettings.importRegistryJSON(Data(#"{"servers":[{"name":"Edited","address":"https://edited.example/"}]}"#.utf8)).snapshot
        let draft = try ConfigDraft(scope: fixture.scope, baseSnapshotID: committed.id,
                                    context: fixture.context(snapshot: committed, operation: edit), changes: [], providerRegistry: currentRows)
        let edited = try await third.configuration.commit(third.configuration.preview(draft, expectedRevision: committed.revision.rawValue))
        let restore = fixture.operation(5)
        let plan = try await third.owner.previewRestoreImportedRegistry(expected: edited.id, reader: third.files,
            context: fixture.context(snapshot: edited, operation: restore), deadline: fixture.deadline)
        XCTAssertEqual(plan.providerRegistryCandidate, committed.providerRegistry)
        XCTAssertNil(plan.importCandidate)
        let restored = try await third.configuration.commit(plan)
        XCTAssertEqual(restored.providerRegistry, committed.providerRegistry)
        let retainedAfterRestore = try await third.configuration.selectedProviderRegistryFile(fixture.scope)
        XCTAssertEqual(retainedAfterRestore, original)
        try await third.store.close()
    }

    func testMalformedAndOversizedImportsDoNotReplaceLastGoodOrEnableOfflineMode() async throws {
        let fixture = try DurableRegistryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try await fixture.configuration.snapshot(fixture.scope)
        let source = fixture.root.appendingPathComponent("untrusted-fixture.json")
        try Data(repeating: 32, count: Int(ConfigurationArtifactReadRequest.maximumCandidateBytes) + 1).write(to: source)
        await expect(.invalidInput) {
            try await fixture.files.retainSelectedFile(source, operation: fixture.operation(1), deadline: fixture.deadline)
        }
        try Data(#"{"servers":[{"name":"invalid","name":"duplicate","address":"https://a.example/"}]}"#.utf8).write(to: source)
        let operation = fixture.operation(2)
        let artifact = try await fixture.files.retainSelectedFile(source, operation: operation, deadline: fixture.deadline)
        await expect(.invalidInput, redacting: "untrusted-fixture.json") {
            try await fixture.owner.previewFileImport(artifact, fileName: source.lastPathComponent,
                expected: original.id, context: fixture.context(snapshot: original, operation: operation),
                operation: operation, deadline: fixture.deadline)
        }
        let snapshot = try await fixture.configuration.snapshot(fixture.scope)
        let selected = try await fixture.configuration.selectedProviderRegistryFile(fixture.scope)
        XCTAssertEqual(snapshot, original)
        XCTAssertNil(selected)
        try await fixture.store.close()
    }

    func testV14RegistrySurvivesWriterUpgradeAndLatestActivityExcludesAccountScopes() async throws {
        let v14 = try DurableRegistryFixture(version: 14)
        defer { try? FileManager.default.removeItem(at: v14.root) }
        let base = try await v14.configuration.snapshot(v14.scope)
        let rows = try ProviderSettings.importRegistryJSON(Data(#"{"servers":[{"name":"Legacy saved","address":"https://legacy.example/"}]}"#.utf8)).snapshot
        let operation = v14.operation(1)
        let draft = try ConfigDraft(scope: v14.scope, baseSnapshotID: base.id,
                                    context: v14.context(snapshot: base, operation: operation), changes: [], providerRegistry: rows)
        let plan = try await v14.configuration.preview(draft, expectedRevision: base.revision.rawValue)
        let saved = try await v14.configuration.commit(plan)
        try await v14.store.close()

        let upgraded = try v14.reopen()
        let cached = try await upgraded.configuration.snapshot(v14.scope)
        XCTAssertEqual(cached, saved)
        let activity = try await upgraded.activity.registrySyncSnapshot(installationID: v14.installation)
        XCTAssertNil(activity.state.importedFileName)
        XCTAssertEqual(activity.revision, 0)
        await expect(.unavailable) {
            try await upgraded.activity.registrySyncSnapshot(installationID: InstallationID(id(61)))
        }
        let value = try ProviderOwnerState(importedFileName: nil, lastDailySyncTimestamp: 12,
            lastDailySyncSuccess: true, lastFailureSyncTimestamp: 13, now: Date())
        await expect(.deadlineExceeded) {
            try await upgraded.activity.persistRegistrySyncState(value, replacing: activity, operation: upgraded.operation(2),
                                                                 deadline: MonotonicDeadline(instant: upgraded.clock.now()))
        }
        let unchanged = try await upgraded.activity.registrySyncSnapshot(installationID: v14.installation)
        XCTAssertEqual(unchanged, activity)
        try await upgraded.store.close()
    }

    func testProtectedExportStagesOnlyCiphertextAndHandoffIsOneUse() async throws {
        let fixture = try DurableRegistryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let base = try await fixture.configuration.snapshot(fixture.scope)
        let rows = try ProviderSettings.importRegistryJSON(Data(#"{"servers":[{"name":"Private provider","address":"https://anisette.internal/"}]}"#.utf8)).snapshot
        let setting = fixture.operation(1)
        let draft = try ConfigDraft(scope: fixture.scope, baseSnapshotID: base.id,
                                    context: fixture.context(snapshot: base, operation: setting), changes: [], providerRegistry: rows)
        let plan = try await fixture.configuration.preview(draft, expectedRevision: base.revision.rawValue)
        let saved = try await fixture.configuration.commit(plan)
        let key = SymmetricKey(size: .bits256)
        let received = RegistryReceivedBytes()
        let transfer = try ProtectedProviderRegistryExport(configuration: fixture.configuration, files: fixture.fileStore,
            installationID: fixture.installation, rootID: id(58), recipientID: id(59), destination: .documentPicker,
            key: key, clock: fixture.clock) { bytes, _ in received.append(bytes) }
        func request(consent: Bool) -> ExportProtection {
            ExportProtection(owner: .anisette, purpose: .providerRegistryExport, recipientID: id(59),
                destination: .documentPicker, format: .providerRegistry, mode: .encrypted, explicitConsent: consent,
                requiresPassphrase: false, passphrase: nil)
        }
        let operation = fixture.operation(2)
        let context = try fixture.context(snapshot: saved, operation: operation)
        await expect(.userRejected) {
            try await fixture.owner.exportProtectedRegistry(expected: saved.id, context: context, operation: operation,
                protection: request(consent: false), transfer: transfer, deadline: fixture.deadline)
        }
        let lease = try await fixture.owner.exportProtectedRegistry(expected: saved.id, context: context, operation: operation,
            protection: request(consent: true), transfer: transfer, deadline: fixture.deadline)
        XCTAssertTrue(received.values.isEmpty)
        let cleanupFailure = try await transfer.handoff(lease)
        XCTAssertNil(cleanupFailure)
        await expect(.staleGeneration) { try await transfer.handoff(lease) }
        XCTAssertEqual(received.values.count, 1)
        let ciphertext = try XCTUnwrap(received.values.first)
        let header = Data("BYSTR-REGISTRY-1".utf8)
        XCTAssertTrue(ciphertext.starts(with: header))
        XCTAssertFalse(String(decoding: ciphertext, as: UTF8.self).contains("anisette.internal"))
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext.dropFirst(header.count)),
                                    using: key, authenticating: header)
        XCTAssertEqual(try ProviderSettings.importRegistryJSON(data).snapshot, rows)
        try await fixture.store.close()
    }

    private func assertCounts(_ fixture: RegistryFixture, network: Int, persistence: Int) async {
        let reads = await fixture.reader.reads
        let writes = await fixture.activity.writes
        XCTAssertEqual(reads, network)
        XCTAssertEqual(writes, persistence)
    }

    private func expect<T>(
        _ code: FailureCode, redacting sentinel: String? = nil, file: StaticString = #filePath, line: UInt = #line,
        _ action: () async throws -> T
    ) async {
        do {
            _ = try await action()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            if let sentinel {
                XCTAssertFalse(String(describing: error).contains(sentinel), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(sentinel), file: file, line: line)
            }
        }
    }
}

private struct RegistryFixture: Sendable {
    let installation = InstallationID(rawValue: id(1))
    let original: ConfigSnapshot
    let configuration: RegistryConfiguration
    let activity: RegistryActivity
    let monotonic = RegistryMonotonic()
    let wall = RegistryWallClock()
    let reader = RegistryReader()
    let owner: AnisetteRegistryAndOfflineList
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000_000_000))

    init(offline: Bool = false) throws {
        original = try Self.makeSnapshot(installation: installation, revision: 1, offline: offline)
        configuration = RegistryConfiguration(original)
        let state = try ProviderOwnerState(importedFileName: "private-fixture-catalog.json",
            lastDailySyncTimestamp: 0, lastDailySyncSuccess: false, lastFailureSyncTimestamp: 0, now: wall.now())
        activity = RegistryActivity(ProviderRegistrySyncSnapshot(installationID: installation, revision: 0, state: state))
        owner = try AnisetteRegistryAndOfflineList(installationID: installation, configuration: configuration,
            listReader: reader, activity: activity, monotonic: monotonic, wallClock: wall)
    }

    func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: id(20 + value)), attemptID: AttemptID(rawValue: id(30 + value)))
    }

    func context(operation value: UInt8) throws -> FrozenContext {
        try FrozenContext(operationID: operation(value).operationID, scope: original.scope.identity,
            configurationRevision: original.revision, generations: ContextGenerations(),
            deadline: OperationDeadline(instant: wall.now().addingTimeInterval(120)), interactionPolicy: .foreground)
    }

    func snapshot(revision: UInt64, offline: Bool, installation: InstallationID? = nil) throws -> ConfigSnapshot {
        try Self.makeSnapshot(installation: installation ?? self.installation, revision: revision, offline: offline)
    }

    private static func makeSnapshot(installation: InstallationID, revision: UInt64, offline: Bool) throws -> ConfigSnapshot {
        let scope = try SettingScope(identity: Scope(installationID: installation))
        let registry = try ProviderRegistrySnapshot(entries: [
            ProviderRegistryEntry(id: id(3), name: "Saved A",
                endpoint: ProviderRegistryEndpoint("https://a.example/opaque?private-query-sentinel"), isHidden: true),
            ProviderRegistryEntry(id: id(4), name: "Saved B", endpoint: ProviderRegistryEndpoint("https://b.example/")),
            ProviderRegistryEntry(id: id(5), name: "Saved C", endpoint: ProviderRegistryEndpoint("https://c.example/")),
        ])
        return try ConfigSnapshot(id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: revision)), scope: scope,
            settings: [ConfigurationSetting(identity: SettingIdentity(id: SettingID("SET-103"), scope: scope),
                value: SettingValue(boolean: offline), businessOwner: .anisette)], providerRegistry: registry)
    }
}

private actor RegistryReader: ProviderListReader {
    private var bytes = Data(#"{"servers":[{"name":"New C","address":"https://c.example/"},{"name":"New A","address":"https://a.example/opaque?private-query-sentinel"},{"name":"New D","address":"https://d.example/","isHidden":true}]}"#.utf8)
    private var gate: RegistryGate?
    private(set) var reads = 0

    func set(_ bytes: Data) { self.bytes = bytes }
    func pause(at gate: RegistryGate) { self.gate = gate }

    func readList(at endpoint: ProviderRegistryEndpoint, deadline: MonotonicDeadline) async throws -> Data {
        reads += 1
        if let gate {
            self.gate = nil
            await gate.pause()
        }
        return bytes
    }
}

private actor RegistryActivity: ProviderRegistrySyncStore {
    private(set) var current: ProviderRegistrySyncSnapshot
    private(set) var writes = 0
    private var fail = false
    private var rejected: OperationIdentity?
    private var confirmed = false

    init(_ initial: ProviderRegistrySyncSnapshot) { current = initial }
    func failNext() { fail = true }
    func confirmNoCommit() { confirmed = true }
    func registrySyncSnapshot(installationID: InstallationID) -> ProviderRegistrySyncSnapshot { current }

    func persistRegistrySyncState(
        _ state: ProviderOwnerState, replacing previous: ProviderRegistrySyncSnapshot, operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) throws -> ProviderRegistrySyncSnapshot {
        writes += 1
        if fail {
            fail = false
            rejected = operation
            throw NSError(domain: "private-backend-registry-sentinel", code: 23)
        }
        guard current == previous else { throw RegistryTestError.unexpectedMutation }
        current = ProviderRegistrySyncSnapshot(installationID: previous.installationID,
                                              revision: previous.revision + 1, state: state)
        return current
    }

    func reconcileRegistrySyncState(
        _ state: ProviderOwnerState, replacing previous: ProviderRegistrySyncSnapshot, operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) -> ProviderRegistrySyncReconciliation {
        confirmed && current == previous && rejected == operation ? .notCommitted : .unresolved
    }
}

private actor RegistryConfiguration: ConfigurationPort {
    private var current: ConfigSnapshot
    init(_ snapshot: ConfigSnapshot) { current = snapshot }
    func set(_ snapshot: ConfigSnapshot) { current = snapshot }
    func snapshot(_ scope: SettingScope) -> ConfigSnapshot { current }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        let definitions = try ProviderSettings.configurationDescriptors().map(\.definition)
        let validation = try draft.validate(against: current,
            definitions: Dictionary(uniqueKeysWithValues: definitions.map { ($0.id, $0) }),
            expectedRevision: expectedRevision, currentGenerations: ContextGenerations(),
            at: Date(timeIntervalSince1970: 10_000_000))
        return try ChangePlan(id: id(11), validation: validation)
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw RegistryTestError.unexpectedMutation }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw RegistryTestError.unexpectedMutation }
}

private enum RegistryTestError: Error { case unexpectedMutation }

private struct RegistryMonotonic: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10) }
}

private final class RegistryWallClock: ConfigurationWorkflowClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = Date(timeIntervalSince1970: 10_000_000)
    func now() -> Date { lock.withLock { instant } }
    func set(_ instant: Date) { lock.withLock { self.instant = instant } }
}

private actor RegistryGate {
    private var arrival: CheckedContinuation<Void, Never>?
    private var resume: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            resume = continuation
            arrival?.resume()
            arrival = nil
        }
    }

    func wait() async {
        if resume != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func open() {
        resume?.resume()
        resume = nil
    }
}

private final class RegistryURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "registry-fixture.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "Accept") == "application/json",
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Authorization") == nil else {
            client?.urlProtocol(self, didFailWithError: RegistryTestError.unexpectedMutation)
            return
        }
        let maximum = Int(ConfigurationArtifactReadRequest.maximumCandidateBytes)
        let status = url.path == "/bad-status" ? 404 : 200
        let headers = url.path == "/header-over" ? ["Content-Length": String(maximum + 1)] : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: RegistryTestError.unexpectedMutation)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body: Data
        switch url.path {
        case "/body-over": body = Data(repeating: 0x20, count: maximum + 1)
        case "/body-exact": body = Data(repeating: 0x20, count: maximum)
        default: body = Data("[]".utf8)
        }
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func id(_ value: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 2, value))
}


private struct SideStoreCatalog: Decodable {
    struct Server: Decodable, Equatable { let name: String; let address: String }
    let servers: [Server]
}

private final class RegistryReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Data] = []
    var values: [Data] { lock.withLock { storage } }
    func append(_ bytes: Data) { lock.withLock { storage.append(bytes) } }
}

private struct DurableRegistryFixture: Sendable {
    let root: URL
    let scope: SettingScope
    let installation: InstallationID
    let store: PrivateStore
    let configuration: ConfigurationRepository
    let activity: ProviderRegistryActivityRepository
    let fileStore: ProtectedFileStore
    let files: ProviderRegistryFileAccess
    let owner: AnisetteRegistryAndOfflineList
    let clock = RegistryMonotonic()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000_000_000))

    init(root existingRoot: URL? = nil, installation: InstallationID = InstallationID(UUID()), version: UInt32 = 15) throws {
        self.installation = installation
        let temporaryRoot = ProcessInfo.processInfo.environment["BYSTORE_ANI0009_FIXTURE_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = existingRoot ?? temporaryRoot.appendingPathComponent("BSTANI0009-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        scope = try SettingScope(installationID: installation)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: id(57)), version: version, minimumReadableVersion: 1)
        let storeRoot = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        store = PrivateStore(rootURL: storeRoot, installationID: installation, clock: clock, writerAuthorized: true)
        let temporaryPath = root.standardizedFileURL.path
        let physicalPath = temporaryPath.hasPrefix("/var/") ? "/private" + temporaryPath : temporaryPath
        let fileRoot = URL(fileURLWithPath: physicalPath, isDirectory: true).appendingPathComponent("files", isDirectory: true)
        fileStore = ProtectedFileStore(rootURL: fileRoot, installationID: installation, clock: clock)
        files = try ProviderRegistryFileAccess(files: fileStore, installationID: installation, rootID: id(56), clock: clock)
        configuration = ConfigurationRepository(store: store, schema: schema, settingSchema: try SettingSchema(
            descriptors: ProviderSettings.configurationDescriptors()), currentGenerations: ContextGenerations(), clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()], clock: clock),
            artifactReader: files, retentionAuthority: files)
        activity = ProviderRegistryActivityRepository(store: store, schema: schema)
        owner = try AnisetteRegistryAndOfflineList(installationID: installation, configuration: configuration,
            listReader: RegistryReader(), activity: activity, monotonic: clock, wallClock: SystemConfigurationWorkflowClock())
    }

    func reopen() throws -> Self { try Self(root: root, installation: installation) }

    func context(snapshot: ConfigSnapshot, operation: OperationIdentity) throws -> FrozenContext {
        try FrozenContext(operationID: operation.operationID, scope: scope.identity,
            configurationRevision: snapshot.revision, generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
    }

    func authorize(_ plan: ChangePlan, operation: OperationIdentity) throws -> ChangePlan {
        let request = try DecisionRequest(id: DecisionID(id(91)), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: ContextGenerations(), deadline: deadline, choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: request.id, operationID: operation.operationID,
                                    attemptID: operation.attemptID, generations: request.generations, choice: .approve)
        let context = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                generations: request.generations)
        let authorization = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: answer,
            validationContext: context, at: clock.now(), expiresAt: plan.validation.context.deadline.instant)
        return try plan.authorizing(authorization, at: Date())
    }

    func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(id(70 + value)), attemptID: AttemptID(id(76 + value)))
    }
}
