@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) @testable import ByStoreWorkflows
import Foundation
import XCTest
#if canImport(ByStore)
@testable import ByStore
import AppIntents
#endif

final class BSTOPS0024Tests: XCTestCase {
    func testProtectedCopyPrecedesTheOrdinaryInstallationAndReleasesOnlyItsHold() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f)
            let worker = await copy.worker()
            guard case .installed(_, let state, _, let cleanup) = try await worker.execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertNil(cleanup)
            XCTAssertEqual(state.currentRecord?.key, f.material.installed)
            XCTAssertLessThan(try XCTUnwrap(f.events.firstIndex(of: "shortcut-copy")), try XCTUnwrap(f.events.firstIndex(of: "acquire")))
            XCTAssertEqual(f.events.filter { $0 == "shortcut-release" }.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "perform" }.count, 1)
            let saved = try await f.record(); XCTAssertEqual(state.currentRecord, saved)
        }
    }

    func testHeadlessAccountOrProfileDecisionRequiresForegroundWithoutDispatch() async throws {
        try await withSourcePipeline(source: .localSelection(UUID()), interaction: .backgroundReadOnly) { f in
            let copy = ShortcutCopy(f)
            guard case .recoveryRequired(let recovery) = try await (await copy.worker()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertEqual(recovery.failure.domain, .userInteraction)
            XCTAssertEqual(recovery.failure.phase, .awaitingDecision)
            XCTAssertEqual(recovery.failure.classification.retry, .userAction)
            XCTAssertNotNil(recovery.resources.original)
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertFalse(f.events.contains("perform"))
            XCTAssertTrue(f.events.contains("shortcut-release"))
        }
    }

    func testForegroundRejectionDoesNotBecomeShortcutAuthorization() async throws {
        try await withSourcePipeline(.decline, source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f)
            guard case .recoveryRequired = try await (await copy.worker()).execute(.init(installation: f.installation())) else { return XCTFail() }
            XCTAssertTrue(f.events.contains("confirm"))
            XCTAssertFalse(f.events.contains("prepare"))
            XCTAssertTrue(f.events.contains("shortcut-release"))
        }
    }

    func testUnknownOutcomeKeepsTheOriginalAttemptAndCannotReplay() async throws {
        try await withSourcePipeline(.lost, source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f), request = try LocalIpaInstallation.Request(installation: f.installation())
            let worker = await copy.worker()
            guard case .recoveryRequired(let recovery) = try await worker.execute(request) else { return XCTFail() }
            XCTAssertEqual(recovery.request.identity, f.material.operation)
            XCTAssertEqual(recovery.failure.effectCertainty, .unknown)
            XCTAssertNotNil(recovery.installation)
            XCTAssertNotNil(recovery.resources.original)
            let previous = f.events
            do { _ = try await worker.execute(request); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            XCTAssertEqual(previous, f.events)
        }
    }

    func testCancellationBeforeCopyDoesNotReadOrInstall() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f), worker = await copy.worker()
            let request = try LocalIpaInstallation.Request(installation: f.installation())
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await worker.execute(request)
            }
            do { _ = try await task.value; XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .cancelled) }
            XCTAssertFalse(f.events.contains("shortcut-copy"))
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testCancellationAfterCopyReleasesCapturedInputWithoutInstallation() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f, mode: .cancel)
            let task = Task { try await (await copy.worker()).execute(.init(installation: f.installation())) }
            do { _ = try await task.value; XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .cancelled) }
            XCTAssertTrue(f.events.contains("shortcut-copy"))
            XCTAssertTrue(f.events.contains("shortcut-release"))
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testDeadlineAfterCopyReleasesInputAndPreservesLastGood() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f, mode: .expire)
            do { _ = try await (await copy.worker()).execute(.init(installation: f.installation())); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .deadlineExceeded) }
            XCTAssertTrue(f.events.contains("shortcut-release"))
            XCTAssertFalse(f.events.contains("acquire"))
            let saved = try await f.record(); XCTAssertNil(saved)
        }
    }

    func testStaleGenerationAfterSuspensionCannotReachThePipeline() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f, mode: .stale)
            do { _ = try await (await copy.worker()).execute(.init(installation: f.installation())); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
            XCTAssertTrue(f.events.contains("shortcut-release"))
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testWrongCopiedOperationScopeGenerationOrArtifactCannotInstall() async throws {
        for mode in [ShortcutCopy.Mode.operation, .scope, .generation, .artifact] {
            try await withSourcePipeline(source: .localSelection(UUID())) { f in
                let copy = ShortcutCopy(f, mode: mode)
                do { _ = try await (await copy.worker()).execute(.init(installation: f.installation())); XCTFail() }
                catch let failure as Failure { XCTAssertEqual(failure.code, mode == .artifact ? .integrityFailure : .staleGeneration) }
                XCTAssertTrue(f.events.contains("shortcut-release"))
                XCTAssertFalse(f.events.contains("acquire"))
            }
        }
    }

    func testCopyFailureDoesNotInstallOrInventAReleasableLease() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f, mode: .storage)
            do { _ = try await (await copy.worker()).execute(.init(installation: f.installation())); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .persistenceFailure) }
            XCTAssertFalse(f.events.contains("shortcut-release"))
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testOpaqueCopyErrorDoesNotExposePrivateFileDiagnostics() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let worker = InstallIpaShortcut(installation: .init(pipeline: f.pipeline()), clock: f,
                current: { _ in }, copy: { _ in throw NSError(domain: "private-shortcut-path-sentinel", code: 7) },
                release: { _ in XCTFail() })
            do { _ = try await worker.execute(.init(installation: f.installation())); XCTFail() }
            catch {
                XCTAssertEqual((error as? Failure)?.code, .unavailable)
                XCTAssertFalse(String(describing: error).contains("private-shortcut-path-sentinel"))
                XCTAssertFalse(String(reflecting: error).contains("private-shortcut-path-sentinel"))
            }
            XCTAssertFalse(f.events.contains("acquire"))
        }
    }

    func testCleanupAndIncorrectReadbackRetainAuthoritativeOutcomeClassification() async throws {
        for mode in [SourcePipelineFixture.Mode.cleanup, .badInstalledRecord] {
            try await withSourcePipeline(mode, source: .localSelection(UUID())) { f in
                let copy = ShortcutCopy(f)
                let outcome = try await (await copy.worker()).execute(.init(installation: f.installation()))
                switch outcome {
                case .installed(_, _, _, let cleanup):
                    XCTAssertEqual(mode, .cleanup); XCTAssertNotNil(cleanup)
                case .recoveryRequired(let recovery):
                    XCTAssertEqual(mode, .badInstalledRecord); XCTAssertNotNil(recovery.resources.original)
                }
                XCTAssertTrue(f.events.contains("shortcut-release"))
            }
        }
    }

    func testRemoteReferenceCannotMasqueradeAsAnIntentFile() async throws {
        try await withSourcePipeline(source: .remote(URL(string: "https://example.invalid/private-shortcut.ipa")!)) { f in
            let copy = ShortcutCopy(f)
            do { _ = try await (await copy.worker()).execute(.init(installation: f.installation())); XCTFail() }
            catch let failure as Failure { XCTAssertEqual(failure.code, .invalidInput) }
            XCTAssertFalse(f.events.contains("shortcut-copy"))
        }
    }

    func testRedactionOfInputAndActualFailure() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let copy = ShortcutCopy(f, mode: .stale)
            let request = try LocalIpaInstallation.Request(installation: f.installation())
            do { _ = try await (await copy.worker()).execute(request); XCTFail() }
            catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
                for value in [String(describing: request), String(reflecting: request), String(describing: failure), String(reflecting: failure)] {
                    XCTAssertFalse(value.contains(f.material.base.installation.rawValue.uuidString))
                    XCTAssertFalse(value.contains(f.material.installed.effectiveBundleID.rawValue))
                    XCTAssertFalse(value.contains("private-shortcut"))
                }
            }
        }
    }
}

private actor ShortcutCopy {
    enum Mode: Equatable { case success, cancel, expire, stale, operation, scope, generation, artifact, storage }
    let f: SourcePipelineFixture
    let mode: Mode
    var held: OriginalPayloadLease?
    init(_ f: SourcePipelineFixture, mode: Mode = .success) { self.f = f; self.mode = mode }
    func worker() -> InstallIpaShortcut {
        InstallIpaShortcut(installation: .init(pipeline: f.pipeline()), clock: f,
            current: { _ in try await self.check() }, copy: { try await self.copy($0) },
            release: { _ in await self.release() })
    }
    func check() throws {
        if mode == .stale && held != nil { throw failure(.staleGeneration) }
    }
    func copy(_ input: AcquisitionSpec) async throws -> ArtifactLease {
        f.note("shortcut-copy")
        XCTAssertEqual(input, f.acquisition)
        if mode == .storage { throw failure(.persistenceFailure) }
        let hold = try await SourcePipelineFixture.captureOriginal(f.material, store: f.store, artifacts: f.artifacts)
        held = hold
        if mode == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
        if mode == .expire { f.move(input.deadline.instant.uptimeNanoseconds) }
        let lease = hold.lease
        return try ArtifactLease(id: lease.id,
            artifact: mode == .artifact ? .init(id: lease.artifact.id, byteCount: lease.artifact.byteCount + 1, storageReferenceID: lease.artifact.storageReferenceID) : lease.artifact,
            operation: mode == .operation ? f.material.base.newOperation() : lease.operation,
            scope: mode == .scope ? .init(installationID: .init(UUID())) : lease.scope,
            generations: mode == .generation ? .init() : lease.generations,
            deadline: lease.deadline, issuedAt: .init(uptimeNanoseconds: 0))
    }
    func release() async {
        f.note("shortcut-release")
        if let held { await f.artifacts.releaseOriginal(held); self.held = nil }
    }
    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: f.material.operation.operationID, attemptID: f.material.operation.attemptID, scope: f.material.scope.scope)
    }
}

#if canImport(ByStore)
@available(iOS 17, *)
final class BSTOPS0024IntentTests: XCTestCase {
    func testSystemFileIsAccessibleInsideTheRegisteredCopyAndInstallLifetime() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let ingress = InstallIPAIntentIngress()
            let data = Data("private-shortcut-file-sentinel".utf8)
            try await ingress.register { input in
                f.note("intent-file-service")
                switch input {
                case .file(let url): XCTAssertEqual(try Data(contentsOf: url), data)
                case .bytes(let bytes): XCTAssertEqual(bytes, data)
                }
                f.note("intent-file-read")
                let result = try await f.pipeline().execute(f.installation())
                if case .recoveryRequired(let recovery) = result {
                    XCTFail("Controlled installation returned \(recovery.failure.code).")
                }
                return result
            }
            defer { XCTAssertTrue(f.events.contains("intent-file-service")); XCTAssertTrue(f.events.contains("intent-file-read")) }
            _ = try await InstallIPAIntent(file: .init(data: data, filename: "private-shortcut-name.ipa"), ingress: ingress).perform()
            XCTAssertTrue(f.events.contains("perform"))
        }
    }

    func testIndependentShortcutDoesNotAlwaysLaunchTheForegroundApplication() {
        XCTAssertFalse(InstallIPAIntent.openAppWhenRun)
        if #available(iOS 26, *) { XCTAssertEqual(InstallIPAIntent.supportedModes, .background) }
    }

    func testFileBackedInputRemainsReadableWhileBorrowedAndIsNotDeletedByIngress() async throws {
        try await withSourcePipeline(source: .localSelection(UUID())) { f in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("BSTOPS0024-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("private-shortcut-sentinel.ipa")
            let data = Data("private-shortcut-data-sentinel".utf8)
            try data.write(to: url)
            let ingress = InstallIPAIntentIngress()
            try await ingress.register { input in
                guard case .file(let supplied) = input else { XCTFail(); throw CancellationError() }
                XCTAssertEqual(supplied.standardizedFileURL, url.standardizedFileURL)
                XCTAssertEqual(try Data(contentsOf: supplied), data)
                XCTAssertFalse(String(describing: input).contains("private-shortcut"))
                XCTAssertFalse(String(reflecting: input).contains("private-shortcut"))
                return try await f.pipeline().execute(f.installation())
            }
            _ = try await InstallIPAIntent(file: .init(fileURL: url), ingress: ingress).perform()
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }

    func testUnregisteredSystemIngressFailsClosedWithoutDisclosingTheFile() async throws {
        do {
            _ = try await InstallIPAIntent(file: .init(data: Data([1]), filename: "private-shortcut-file.ipa"), ingress: .init()).perform()
            XCTFail()
        } catch let failure as InstallIPAIntentFailure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertFalse(String(reflecting: failure).contains("private-shortcut"))
        }
    }

    func testCancelledSystemIngressDoesNotInvokeTheRegisteredService() async throws {
        let ingress = InstallIPAIntentIngress()
        try await ingress.register { _ in XCTFail("Cancelled ingress reached the owner"); throw CancellationError() }
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await InstallIPAIntent(file: .init(data: Data([1]), filename: "private.ipa"), ingress: ingress).perform()
        }
        do { _ = try await work.value; XCTFail() }
        catch let failure as InstallIPAIntentFailure { XCTAssertEqual(failure.code, .cancelled) }
    }

    func testHeadlessRecoveryIsReportedAsForegroundRequiredAndNeverSuccess() async throws {
        try await withSourcePipeline(source: .localSelection(UUID()), interaction: .backgroundReadOnly) { f in
            let ingress = InstallIPAIntentIngress()
            try await ingress.register { _ in try await f.pipeline().execute(f.installation()) }
            do {
                _ = try await InstallIPAIntent(file: .init(data: Data([1]), filename: "private.ipa"), ingress: ingress).perform()
                XCTFail()
            } catch let failure as InstallIPAIntentFailure { XCTAssertEqual(failure.code, .unavailable) }
            XCTAssertFalse(f.events.contains("perform"))
        }
    }

    func testCompositionCannotReplaceAnAlreadyRegisteredOwner() async throws {
        let ingress = InstallIPAIntentIngress()
        try await ingress.register { _ in throw CancellationError() }
        do { try await ingress.register { _ in throw CancellationError() }; XCTFail() }
        catch let failure as InstallIPAIntentFailure { XCTAssertEqual(failure.code, .conflictingIdentity) }
    }

    func testEmptyMemoryFileDoesNotInvokeTheRegisteredService() async throws {
        let ingress = InstallIPAIntentIngress()
        try await ingress.register { _ in XCTFail("Empty file reached the owner"); throw CancellationError() }
        do { _ = try await InstallIPAIntent(file: .init(data: Data(), filename: "private.ipa"), ingress: ingress).perform(); XCTFail() }
        catch let failure as InstallIPAIntentFailure { XCTAssertEqual(failure.code, .invalidInput) }
    }

    func testRemoteURLCannotBecomeAFileImportOrTriggerANetworkRead() async throws {
        let ingress = InstallIPAIntentIngress()
        try await ingress.register { _ in XCTFail("Remote URL reached the owner"); throw CancellationError() }
        do {
            _ = try await InstallIPAIntent(file: .init(fileURL: URL(string: "https://example.invalid/private.ipa")!), ingress: ingress).perform()
            XCTFail()
        } catch let failure as InstallIPAIntentFailure { XCTAssertEqual(failure.code, .invalidInput) }
    }
}
#endif
