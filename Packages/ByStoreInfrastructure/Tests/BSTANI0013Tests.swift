import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class BSTANI0013Tests: XCTestCase {
    func testPinnedProtectedImportUsesFreshM17LeaseAndPreservesBothExactImages() async throws {
        let f = try ADIStageFixture()
        let permit = try f.permit()
        let staging = f.staging(permit)
        let file = try await f.protectedPackage()
        let lease = try await f.lease(file)
        let candidate = try await staging.stage(.pinnedManifest(f.encoded), from: lease, capability: f.capability, scope: f.scope)
        XCTAssertEqual(candidate.file, file)
        XCTAssertEqual(candidate.scope, f.scope)
        XCTAssertEqual(candidate.manifest, f.manifest)
        await expect(.staleGeneration) {
            _ = try await staging.withVerifiedImages(candidate, from: lease, capability: f.capability) { _, _ in true }
        }
        let stored = try await staging.withVerifiedImages(candidate, from: f.lease(file), capability: f.capability) {
            (Data($0), Data($1))
        }
        XCTAssertEqual(stored.0, f.payloads[0].bytes)
        XCTAssertEqual(stored.1, f.payloads[1].bytes)
        XCTAssertEqual(candidate.file.revision, file.revision)
        XCTAssertFalse(String(describing: candidate).contains("private-fixture"))
        XCTAssertFalse(String(reflecting: candidate).contains(f.scope.providerID.rawValue))
    }

    func testSignedRemoteODAAdmissionAndNoPolicyFallback() async throws {
        let f = try ADIStageFixture(origin: .remoteODA(approvedChannel: "https://private-fixture.example.invalid/adi"))
        let key = Curve25519.Signing.PrivateKey()
        let permit = try f.permit(trust: .authenticatedReleaseKey(key.publicKey.rawRepresentation))
        let staging = f.staging(permit)
        let file = try await f.protectedPackage()
        let signed = try key.signature(for: f.encoded)
        let candidate = try await staging.stage(.signedManifest(f.encoded, signature: signed),
            from: f.lease(file), capability: f.capability, scope: f.scope)
        XCTAssertEqual(candidate.manifest.origin, f.manifest.origin)
        XCTAssertFalse(String(describing: candidate.manifest.origin).contains("private-fixture"))
        XCTAssertFalse(String(reflecting: candidate.manifest.origin).contains("private-fixture"))
        XCTAssertFalse(String(reflecting: ADICandidateStaging.Origin.protectedImport(
            approvedOrigin: "private-fixture-import")).contains("private-fixture"))
        await expect(.userRejected) {
            _ = try await staging.stage(.pinnedManifest(f.encoded), from: f.lease(file), capability: f.capability, scope: f.scope)
        }
        let foreign = try Curve25519.Signing.PrivateKey().signature(for: f.encoded)
        await expect(.integrityFailure) {
            _ = try await staging.stage(.signedManifest(f.encoded, signature: foreign),
                from: f.lease(file), capability: f.capability, scope: f.scope)
        }
    }

    func testAuthenticityBindsTheExactCanonicalManifest() async throws {
        let f = try ADIStageFixture()
        let key = Curve25519.Signing.PrivateKey()
        let file = try await f.protectedPackage()
        let staging = f.staging(try f.permit(trust: .authenticatedReleaseKey(key.publicKey.rawRepresentation)))
        let withWhitespace = f.encoded + Data([0x20])
        let earlierSignature = try key.signature(for: f.encoded)
        await expect(.integrityFailure) {
            _ = try await staging.stage(.signedManifest(withWhitespace, signature: earlierSignature),
                from: f.lease(file), capability: f.capability, scope: f.scope)
        }
        await expect(.invalidInput) {
            _ = try await staging.stage(.signedManifest(withWhitespace, signature: key.signature(for: withWhitespace)),
                from: f.lease(file), capability: f.capability, scope: f.scope)
        }
        let alternative = f.staging(try f.permit())
        await expect(.integrityFailure) {
            _ = try await alternative.stage(.pinnedManifest(withWhitespace),
                from: f.lease(file), capability: f.capability, scope: f.scope)
        }
    }

    func testWrongOriginRollbackAndMissingRightsRejectWithoutConsumingARead() async throws {
        let f = try ADIStageFixture()
        let file = try await f.protectedPackage()
        let lease = try await f.lease(file)
        let candidates = [
            try f.permit(origin: .remoteODA(approvedChannel: "https://private-fixture.example.invalid")),
            try f.permit(minimumRelease: f.manifest.release + 1),
            try f.permit(acts: [.borrow]),
            try f.permit(status: .withdrawn)
        ]
        for permit in candidates {
            await expect(.userRejected) {
                _ = try await f.staging(permit).stage(.pinnedManifest(f.encoded), from: lease,
                    capability: f.capability, scope: f.scope)
            }
        }
        let candidate = try await f.staging(f.permit()).stage(.pinnedManifest(f.encoded), from: lease,
            capability: f.capability, scope: f.scope)
        XCTAssertEqual(candidate.manifest.release, f.manifest.release)
    }

    func testIdentifiersOutsideSixteenBytesOrOutsideCurrentProfileAreRejected() async throws {
        for size in [0, 15, 17] {
            let f = try ADIStageFixture(identifier: Data(repeating: 3, count: size))
            let file = try await f.protectedPackage()
            await expect(.integrityFailure) {
                _ = try await f.staging(f.permit()).stage(.pinnedManifest(f.encoded), from: f.lease(file),
                    capability: f.capability, scope: f.scope)
            }
        }
        let f = try ADIStageFixture()
        let file = try await f.protectedPackage()
        await expect(.integrityFailure) {
            _ = try await f.staging(f.permit(identifier: Data(repeating: 9, count: 16)))
                .stage(.pinnedManifest(f.encoded), from: f.lease(file), capability: f.capability, scope: f.scope)
        }
    }

    func testExtraOrNestedMemberAndIncompatibleImageAreRejected() async throws {
        let first = ADIStageFixture.syntheticImage(marker: 1)
        let second = ADIStageFixture.syntheticImage(marker: 2)
        var wrongArchitecture = second
        wrongArchitecture[18] = 62
        for supplied in [
            [ADIStageFixture.Member("paper.so", first), .init("pencil.so", second), .init("private-extra", Data([1]))],
            [ADIStageFixture.Member("sub/paper.so", first), .init("pencil.so", second)]
        ] {
            let f = try ADIStageFixture(packaged: supplied)
            let file = try await f.protectedPackage()
            await expect(.integrityFailure) {
                _ = try await f.staging(f.permit()).stage(.pinnedManifest(f.encoded), from: f.lease(file),
                    capability: f.capability, scope: f.scope)
            }
        }
        let oversized = Data(count: Int(ADICandidateStaging.maximumImageBytes) + 1)
        for unsupported in [wrongArchitecture, oversized] {
            let f = try ADIStageFixture(payloads: [.init("paper.so", first), .init("pencil.so", unsupported)])
            let file = try await f.protectedPackage()
            await expect(.integrityFailure) {
                _ = try await f.staging(f.permit()).stage(.pinnedManifest(f.encoded), from: f.lease(file),
                    capability: f.capability, scope: f.scope)
            }
        }
    }

    func testSubstitutedBytesAndPermitChangesPreserveLastGoodReference() async throws {
        let f = try ADIStageFixture()
        let register = ADIPermitState(try f.permit())
        let staging = ADICandidateStaging(files: f.files, current: { _ in await register.permit }, clock: f.clock)
        let file = try await f.protectedPackage()
        let candidate = try await staging.stage(.pinnedManifest(f.encoded), from: f.lease(file),
            capability: f.capability, scope: f.scope)
        let repacked = try await f.protectedPackage(extra: Data([1]))
        await expect(.staleGeneration) {
            _ = try await staging.withVerifiedImages(candidate, from: f.lease(repacked), capability: f.capability) { _, _ in
                XCTFail("An unrelated file cannot lend stage bytes.")
            }
        }
        await expect(.integrityFailure) {
            _ = try await staging.stage(.pinnedManifest(f.encoded), from: f.lease(repacked), capability: f.capability, scope: f.scope)
        }

        let rejected = try f.permit(status: .withdrawn)
        await register.set(rejected)
        await expect(.userRejected) {
            _ = try await staging.withVerifiedImages(candidate, from: f.lease(file), capability: f.capability) { _, _ in
                XCTFail("A withdrawn permit cannot lend stage bytes.")
            }
        }
        let raw = try await f.rawBytes(file)
        XCTAssertEqual(raw, f.package)
        XCTAssertEqual(candidate.file, file)
    }

    func testExpiryAndGenerationRevalidationRefuseStage() async throws {
        let f = try ADIStageFixture()
        let file = try await f.protectedPackage()
        let different = ContextGenerations(account: .init(rawValue: 9))
        let wrong = f.staging(try f.permit(generations: different))
        await expect(.staleGeneration) {
            _ = try await wrong.stage(.pinnedManifest(f.encoded), from: f.lease(file), capability: f.capability, scope: f.scope)
        }
        let lease = try await f.lease(file)
        let permit = try f.permit()
        let clock = f.clock
        let expired = ADICandidateStaging(files: f.files, current: { _ in
            clock.advance(to: lease.deadline.instant)
            return permit
        }, clock: clock)
        await expect(.deadlineExceeded) {
            _ = try await expired.stage(.pinnedManifest(f.encoded), from: lease, capability: f.capability, scope: f.scope)
        }
    }

    func testApprovedPhase2DSyntheticPairThroughProtectedStagingAndReadback() async throws {
        guard let path = ProcessInfo.processInfo.environment["BYSTORE_ADI_LAB_ROOT"] else {
            throw XCTSkip("This qualification uses the externally retained approved Phase 2D fixture root.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let paper = try Data(contentsOf: root.appendingPathComponent("paper.so"))
        let pencil = try Data(contentsOf: root.appendingPathComponent("pencil.so"))
        XCTAssertEqual(try ADIStageFixture.identity(paper).digest,
            try ByStoreDomain.SHA256Digest(hex: "041d76c8600c174f604be40818fcb9b00f8d69075cca9455705f7d83b0cdc973"))
        XCTAssertEqual(try ADIStageFixture.identity(pencil).digest,
            try ByStoreDomain.SHA256Digest(hex: "5c24e727799375c5856696860f2a91690ea67758579ba520c1dfc77b9b1db628"))
        let f = try ADIStageFixture(payloads: [.init("paper.so", paper), .init("pencil.so", pencil)])
        let file = try await f.protectedPackage()
        let staging = f.staging(try f.permit())
        let candidate = try await staging.stage(.pinnedManifest(f.encoded), from: f.lease(file),
            capability: f.capability, scope: f.scope)
        let pair = try await staging.withVerifiedImages(candidate, from: f.lease(file), capability: f.capability) {
            (Data($0), Data($1))
        }
        XCTAssertEqual(pair.0, paper)
        XCTAssertEqual(pair.1, pencil)
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected typed rejection.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: problem).contains("private-fixture"))
            XCTAssertFalse(String(reflecting: problem).contains("private-extra"))
        } catch {
            XCTFail("Expected a typed Failure.", file: file, line: line)
        }
    }
}

final class ADIStageFixture: Sendable {
    struct Member: Sendable {
        let name: String
        let bytes: Data
        init(_ name: String, _ bytes: Data) { self.name = name; self.bytes = bytes }
    }

    let root: URL
    let scope: ProviderScope
    let capability: FileScope
    let files: ProtectedFileStore
    let manifest: ADICandidateStaging.Manifest
    let encoded: Data
    let package: Data
    let payloads: [Member]
    let clock = ADILabClock()
    private let source = ADILabSource()

    init(origin: ADICandidateStaging.Origin = .protectedImport(approvedOrigin: "private-fixture-reviewed-origin"),
         identifier: Data = Data(UInt8(0)..<UInt8(16)), payloads: [Member]? = nil, packaged: [Member]? = nil) throws {
        let installation = InstallationID(UUID())
        scope = ProviderScope(installationID: installation, owner: .account(AccountID(UUID())),
            revision: ProviderRevision(providerID: .init(rawValue: "private-fixture-provider"),
                configurationRevision: .init(rawValue: 7), generation: .init(rawValue: 3)))
        let scopeProjection = try scope.protectedStorageScope()
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let rootDigest = try Self.identity(Data("\(installation.rawValue.uuidString)|anisette|none".utf8)).digest.bytes
        let id = UUID(uuid: (rootDigest[0], rootDigest[1], rootDigest[2], rootDigest[3],
            rootDigest[4], rootDigest[5], rootDigest[6], rootDigest[7], rootDigest[8], rootDigest[9],
            rootDigest[10], rootDigest[11], rootDigest[12], rootDigest[13], rootDigest[14], rootDigest[15]))
        capability = try FileScope(rootID: id, owner: .anisette, operation: operation, scope: scopeProjection,
            generations: .init(account: .init(rawValue: 5)), allowedActions: [.read, .write, .rename],
            deadline: .init(instant: .init(uptimeNanoseconds: 10_000_000_000)))
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let candidate = configured ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let path = candidate.hasPrefix("/var/") ? "/private" + candidate : candidate
        let base = URL(fileURLWithPath: path, isDirectory: true)
        root = base.appendingPathComponent("byStore-adi-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        files = ProtectedFileStore(rootURL: root, installationID: installation, sourceAccess: source, clock: clock,
                                   maximumBytes: ADICandidateStaging.maximumPackageBytes)
        self.payloads = payloads ?? [.init("paper.so", Self.syntheticImage(marker: 1)),
                                    .init("pencil.so", Self.syntheticImage(marker: 2))]
        package = try Self.zip(packaged ?? self.payloads, at: root.appendingPathComponent("fixture.zip"))
        manifest = try .init(origin: origin, release: 11, identifier: identifier, package: Self.identity(package),
            images: self.payloads.map { try .init(name: $0.name, file: Self.identity($0.bytes)) })
        encoded = try manifest.canonicalEncoding()
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func permit(origin: ADICandidateStaging.Origin? = nil, minimumRelease: UInt64 = 10, identifier: Data? = nil,
                trust: ADICandidateStaging.Trust? = nil, acts: Set<ADICandidateStaging.Act> = [.stage, .borrow],
                status: ADICandidateStaging.Status = .current, generations: ContextGenerations? = nil) throws
        -> ADICandidateStaging.Permit {
        try .init(scope: scope, generations: generations ?? capability.generations, rootID: capability.rootID,
            origin: origin ?? manifest.origin, release: manifest.release, minimumRelease: minimumRelease,
            identifier: identifier ?? manifest.identifier, package: manifest.package, images: manifest.images,
            trust: trust ?? .independentlyPinnedManifest(Self.identity(encoded).digest),
            acts: acts, status: status, deadline: capability.deadline)
    }

    func staging(_ permit: ADICandidateStaging.Permit) -> ADICandidateStaging {
        .init(files: files, current: { _ in permit }, clock: clock)
    }

    func protectedPackage(extra: Data = Data()) async throws -> ProtectedFileReference {
        let bytes = package + extra
        let identity = try Self.identity(bytes)
        let ref = try ArtifactRef(id: .init(digest: .init(digest: identity.digest), kind: .init(rawValue: "adi-lab-archive")),
            byteCount: identity.byteCount, storageReferenceID: UUID())
        source.retain(bytes, for: ref.storageReferenceID)
        let stage = try ProtectedFileStage(id: UUID(), source: .artifact(ref), operation: capability.operation,
            scope: capability.scope, generations: capability.generations, digest: identity.digest,
            byteCount: identity.byteCount, deadline: capability.deadline)
        let staged = try await files.files(.stage(stage), authorization: capability)
        guard case .staged(let stagedFile) = staged.outcome else { throw ADIFixtureFailure.wrongSource }
        let promoted = try await files.files(.promote(stagedFile, expectedRevision: stagedFile.revision), authorization: capability)
        guard case .promoted(let file) = promoted.outcome else { throw ADIFixtureFailure.wrongSource }
        return file
    }

    func lease(_ file: ProtectedFileReference) async throws -> ProtectedFileReadLease {
        let result = try await files.files(.read(file, leaseDeadline: capability.deadline), authorization: capability)
        guard case .readLease(let lease) = result.outcome else { throw ADIFixtureFailure.wrongSource }
        return lease
    }

    func rawBytes(_ file: ProtectedFileReference) async throws -> Data {
        var result = Data()
        try await files.withBorrowedFile(lease(file), authorization: capability) { result = Data($0) }
        return result
    }

    static func identity(_ data: Data) throws -> ADICandidateStaging.FileIdentity {
        .init(byteCount: UInt64(data.count), digest: try ByStoreDomain.SHA256Digest(bytes: Data(CryptoKit.SHA256.hash(data: data))))
    }

    private static func zip(_ entries: [Member], at url: URL) throws -> Data {
        let archive = try Archive(url: url, accessMode: .create)
        for member in entries {
            try archive.addEntry(with: member.name, type: .file, uncompressedSize: Int64(member.bytes.count),
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000), permissions: 0o644,
                compressionMethod: .none) { offset, count in
                    let start = Int(offset)
                    return member.bytes.subdata(in: start..<start + count)
                }
        }
        return try Data(contentsOf: url)
    }

    static func syntheticImage(marker: UInt8) -> Data {
        var file = Data(count: 0x240)
        file.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1])
        func store(_ value: UInt64, at offset: Int, bytes: Int) {
            for index in 0..<bytes { file[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }
        store(3, at: 16, bytes: 2)
        store(183, at: 18, bytes: 2)
        store(1, at: 20, bytes: 4)
        store(0x100, at: 24, bytes: 8)
        store(64, at: 32, bytes: 8)
        store(0x200, at: 40, bytes: 8)
        store(64, at: 52, bytes: 2)
        store(56, at: 54, bytes: 2)
        store(1, at: 56, bytes: 2)
        store(64, at: 58, bytes: 2)
        store(1, at: 60, bytes: 2)
        store(1, at: 64, bytes: 4)
        store(5, at: 68, bytes: 4)
        store(0x100, at: 72, bytes: 8)
        store(0x100, at: 80, bytes: 8)
        store(32, at: 96, bytes: 8)
        store(32, at: 104, bytes: 8)
        store(0x1000, at: 112, bytes: 8)
        file[0x100] = marker
        return file
    }
}

private final class ADILabSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [UUID: Data] = [:]
    func retain(_ bytes: Data, for id: UUID) { lock.withLock { data[id] = bytes } }
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let reference) = source, authorization.owner == .anisette,
              let bytes = lock.withLock({ data[reference.storageReferenceID] }) else { throw ADIFixtureFailure.wrongSource }
        try bytes.withUnsafeBytes(body)
    }
}

final class ADILabClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 5)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private actor ADIPermitState {
    private(set) var permit: ADICandidateStaging.Permit
    init(_ permit: ADICandidateStaging.Permit) { self.permit = permit }
    func set(_ next: ADICandidateStaging.Permit) { permit = next }
}

private enum ADIFixtureFailure: Error { case wrongSource }
