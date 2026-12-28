@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class BSTBAK0005Tests: XCTestCase {
    func testAuthenticatedZIPRoundTripThenConfinedExtractionAndManifestReadback() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let manifest = Data(#"{"schema":1,"fixture":"local backup"}"#.utf8)
        let contents = Data(repeating: 0x7b, count: BSTBCodec.chunkBytes + 17)
        let zip = try makeZIP(manifest: manifest, contents: contents)
        let sealed = try seal(zip, in: fixture.root, manifest: manifest)
        let stage = try makeStage(fixture.root, bytes: UInt64(zip.count))
        defer { try? stage.discard() }
        let identity = BSTXCodec.Context(operation: fixture.newOperation(), scope: fixture.scope,
                                         deadline: fixture.deadline, clock: fixture.clock)
        let receipt = try open(sealed.bytes, stage: stage, expected: sealed.receipt.backup, identity: identity)
        XCTAssertEqual(receipt.operation, identity.operation)
        XCTAssertEqual(receipt.scope, fixture.scope)
        XCTAssertEqual(receipt.stageID, stage.id)
        XCTAssertNotEqual(receipt.stageID, sealed.receipt.stageID)
        XCTAssertEqual(receipt.backup, sealed.receipt.backup)
        XCTAssertEqual(receipt.archiveDigest, sealed.receipt.archiveDigest)
        XCTAssertEqual(receipt.frameCount, 2)
        XCTAssertEqual(receipt.archiveDigest, try digest(zip))
        let candidate = try Data(contentsOf: stage.url.appendingPathComponent(BSTBCodec.candidateName))
        XCTAssertEqual(candidate, zip)

        let stages = fixture.root.appendingPathComponent("m08-stages", isDirectory: true)
        try FileManager.default.createDirectory(at: stages, withIntermediateDirectories: false)
        let adapter = ConfinedArchiveAdapter(files: fixture.files, stageParent: stages, clock: fixture.clock)
        let operation = identity.operation
        let (artifact, file) = try await fixture.place(candidate, operation: operation, kind: "backup")
        XCTAssertEqual(file.digest, receipt.archiveDigest)
        XCTAssertEqual(file.byteCount, receipt.plaintextBytes)
        let authorization = try FileScope(rootID: file.rootID, owner: file.owner, operation: operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read, .delete], deadline: fixture.deadline)
        let protectedRead = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: authorization)
        guard case .readLease(let lease) = protectedRead.outcome else { return XCTFail("No protected candidate lease") }
        let job = try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: file.scope,
            generations: file.generations, deadline: fixture.deadline, issuedAt: fixture.clock.now())
        let extracted = try await adapter.extract(lease, for: job, authorization: authorization, policy: ArchivePolicy())
        try await adapter.withStage(extracted, authorization: authorization) { root in
            let extractedManifest = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
            XCTAssertEqual(extractedManifest, manifest)
            XCTAssertEqual(try digest(extractedManifest), receipt.backup.manifestDigest.digest)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("App/Documents/fixture")), contents)
        }
        try await adapter.release(extracted, authorization: authorization)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: stages.path).isEmpty)
        if let output = reportRoot {
            try sealed.bytes.write(to: output.appendingPathComponent("interop.bstb"), options: .atomic)
            try zip.write(to: output.appendingPathComponent("interop.zip"), options: .atomic)
            try manifest.write(to: output.appendingPathComponent("interop-manifest.json"), options: .atomic)
        }
    }

    func testPublicHeaderAndDeclaredLengthsRejectBeforeAnyPlaintextWrite() throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let source = try seal(Data(repeating: 42, count: 40), in: fixture.root)
        for (offset, code) in [(0, FailureCode.invalidInput), (5, .invalidInput), (9, .invalidInput),
                               (17, .invalidInput), (21, .invalidInput), (22, .integrityFailure), (30, .invalidInput)] {
            var changed = source.bytes
            changed[offset] ^= 0x01
            let stage = try makeStage(fixture.root)
            defer { try? stage.discard() }
            expect(code) { _ = try open(changed, stage: stage) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stage.url.path), [])
        }
        let stage = try makeStage(fixture.root)
        defer { try? stage.discard() }
        expect(.invalidInput) {
            _ = try BSTBCodec.open(containerBytes: BSTBCodec.maximumContainerBytes + 1, passwordUTF8: Self.password,
                expectedBackup: nil, writer: stage, context: context(), revalidate: {}) { _ in
                XCTFail("Oversized input must be rejected before the first read"); return Data()
            }
        }
        for size in [UInt64(0), BSTBCodec.maximumZIPBytes + 1] {
            expect(.invalidInput) {
                _ = try BSTBCodec.seal(plaintextBytes: size, backup: source.receipt.backup, passwordUTF8: Self.password,
                    writer: stage, context: context(), revalidate: {}) { _ in
                    XCTFail("Invalid plaintext extent must be rejected before the first read"); return Data()
                }
            }
        }
    }

    func testReorderedDuplicateMissingTrailingAndCorruptFramesCannotComplete() throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let length = BSTBCodec.chunkBytes
        let source = try seal(Data(repeating: 0x19, count: length) + Data(repeating: 0xfa, count: length), in: fixture.root)
        let lastGood = fixture.root.appendingPathComponent("last-good")
        let prior = Data("previous verified backup".utf8)
        try prior.write(to: lastGood)
        let frameSize = length + 24
        let start = source.bytes.count - 2 * frameSize
        let header = Data(source.bytes.prefix(start))
        let first = Data(source.bytes[start..<(start + frameSize)])
        let second = Data(source.bytes.suffix(frameSize))
        let reorder = header + second + first
        let duplicate = header + first + first
        var lengthMismatch = source.bytes
        lengthMismatch[start + 7] ^= 1
        var wrongTag = source.bytes
        wrongTag[wrongTag.count - 1] ^= 1
        var wrongCipher = source.bytes
        wrongCipher[start + 8] ^= 1
        for bad in [reorder, duplicate, lengthMismatch, wrongTag, wrongCipher] {
            let stage = try makeStage(fixture.root)
            expect(.integrityFailure) { _ = try open(bad, stage: stage) }
            try stage.discard()
            XCTAssertFalse(FileManager.default.fileExists(atPath: stage.url.path))
            XCTAssertEqual(try Data(contentsOf: lastGood), prior)
        }
        for bad in [Data(source.bytes.dropLast()), source.bytes + Data([5]), header + first] {
            let stage = try makeStage(fixture.root)
            defer { try? stage.discard() }
            expect(.invalidInput) { _ = try open(bad, stage: stage) }
            expect(.integrityFailure) { _ = try open(bad, stage: stage, bound: UInt64(source.bytes.count)) }
            XCTAssertEqual(try Data(contentsOf: lastGood), prior)
        }
    }

    func testWrongPasswordAndMismatchedBackupCannotExposeCandidate() throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let source = try seal(Data("sensitive-bstb-payload".utf8), in: fixture.root)
        let stage = try makeStage(fixture.root)
        defer { try? stage.discard() }
        expect(.integrityFailure) { _ = try open(source.bytes, stage: stage, password: Data("incorrect password".utf8)) }
        let wrongRecord = BackupID(recordID: .init(UUID()), manifestDigest: source.receipt.backup.manifestDigest)
        let wrongManifest = BackupID(recordID: source.receipt.backup.recordID,
                                      manifestDigest: .init(digest: try digest(Data([1]))))
        for expected in [wrongRecord, wrongManifest] {
            expect(.staleGeneration) { _ = try open(source.bytes, stage: stage, expected: expected) }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stage.url.path), [])
        XCTAssertFalse(String(reflecting: source.receipt).contains(source.receipt.backup.recordID.rawValue.uuidString))
    }

    func testGenerationAndDeadlineChangesDuringReadPreventReceipt() throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let input = try seal(Data(repeating: 5, count: BSTBCodec.chunkBytes + 3), in: fixture.root)
        let expired = FixtureBSTBClock()
        for code in [FailureCode.staleGeneration, .deadlineExceeded] {
            let stage = try makeStage(fixture.root)
            defer { try? stage.discard() }
            var invalid = false
            let clock = code == .deadlineExceeded ? expired : FixtureBSTBClock()
            expect(code) {
                _ = try open(input.bytes, stage: stage, clock: clock, revalidate: {
                    if invalid { throw testFailure(.staleGeneration, context: try context()) }
                }, observedRead: { offset in
                    guard offset > BSTBCodec.chunkBytes else { return }
                    if code == .deadlineExceeded { expired.expire() } else { invalid = true }
                })
            }
        }
    }

    func testCancellationAfterFirstFramePreventsReceipt() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let input = try seal(Data(repeating: 19, count: BSTBCodec.chunkBytes + 4), in: fixture.root)
        let stage = try makeStage(fixture.root)
        defer { try? stage.discard() }
        let firstFrameEnd = input.bytes.count - (4 + 24)
        let result = await Task {
            Result { try open(input.bytes, stage: stage, observedRead: { offset in
                if offset > firstFrameEnd { withUnsafeCurrentTask { $0?.cancel() } }
            }) }
        }.value
        expect(.cancelled) { _ = try result.get() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.url.path))
    }

    func testStorageAndCleanupFailuresLeaveOnlyAnOwnerRetainedStage() throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let source = try seal(Data("sensitive-bstb-payload".utf8), in: fixture.root)
        let stage = try makeStage(fixture.root, fault: { point, _ in point == .afterFileClose || point == .beforeDiscard })
        expect(.persistenceFailure) { _ = try open(source.bytes, stage: stage) }
        XCTAssertThrowsError(try stage.discard())
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.url.path))
    }

    func testMultiGiBStreamingKeepsReadsBoundedAndVerifiesExactStagedLength() throws {
        // Runs only in the capacity-preflighted host workspace used for the evidence lane.
        let root = try XCTUnwrap(reportRoot, "BYSTORE_BSTB_TEST_ROOT must name a preflighted host workspace")
        let bytes: UInt64 = 2 * 1_024 * 1_024 * 1_024 + 3
        let source = try makeStage(root, bytes: bytes + 100_000)
        defer { try? source.discard() }
        let target = try makeStage(root, bytes: bytes)
        defer { try? target.discard() }
        let block = Data(repeating: 0x48, count: BSTBCodec.chunkBytes)
        var remaining = bytes
        var writeReadMax = 0
        let backup = try backupID(manifest: Data("multi-GiB synthetic stream manifest".utf8))
        let sealed = try BSTBCodec.seal(plaintextBytes: bytes, backup: backup, passwordUTF8: Self.password,
            writer: source, context: context(), revalidate: {}) { maxBytes in
            writeReadMax = max(writeReadMax, maxBytes)
            let count = Int(min(UInt64(maxBytes), remaining))
            remaining -= UInt64(count)
            return count == block.count ? block : Data(block.prefix(count))
        }
        let encrypted = source.url.appendingPathComponent(BSTBCodec.encryptedName)
        let total = try fileSize(encrypted)
        let input = try FileHandle(forReadingFrom: encrypted)
        defer { try? input.close() }
        var readMax = 0
        let opened = try BSTBCodec.open(containerBytes: total, passwordUTF8: Self.password, expectedBackup: backup,
            writer: target, context: context(), revalidate: {}) { maxBytes in
            readMax = max(readMax, maxBytes)
            return try input.read(upToCount: maxBytes) ?? Data()
        }
        XCTAssertEqual(sealed.backup, opened.backup)
        XCTAssertEqual(sealed.archiveDigest, opened.archiveDigest)
        XCTAssertEqual(sealed.frameCount, opened.frameCount)
        XCTAssertEqual(sealed.plaintextBytes, opened.plaintextBytes)
        XCTAssertEqual(opened.stageID, target.id)
        XCTAssertEqual(try fileSize(target.url.appendingPathComponent(BSTBCodec.candidateName)), bytes)
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(writeReadMax, BSTBCodec.chunkBytes)
        XCTAssertEqual(readMax, BSTBCodec.chunkBytes)
        let proof = ["plaintext_bytes": bytes, "container_bytes": total,
                     "frames": UInt64(opened.frameCount), "max_plaintext_read": UInt64(writeReadMax),
                     "max_container_read": UInt64(readMax)]
        try JSONEncoder().encode(proof).write(to: root.appendingPathComponent("large-stream-proof.json"), options: .atomic)
    }

    private func seal(_ bytes: Data, in parent: URL, manifest: Data = Data("fixture manifest".utf8)) throws
        -> (bytes: Data, receipt: BSTBCodec.Receipt) {
        let stage = try makeStage(parent, bytes: UInt64(bytes.count))
        defer { try? stage.discard() }
        var offset = 0
        let receipt = try BSTBCodec.seal(plaintextBytes: UInt64(bytes.count), backup: backupID(manifest: manifest),
            passwordUTF8: Self.password, writer: stage, context: context(), revalidate: {}) { length in
            let end = min(offset + min(length, 28_927), bytes.count)
            defer { offset = end }
            return Data(bytes[offset..<end])
        }
        return (try Data(contentsOf: stage.url.appendingPathComponent(BSTBCodec.encryptedName)), receipt)
    }

    private func open(_ bytes: Data, stage: ArchiveStageWriter, expected: BackupID? = nil, password: Data = BSTBAK0005Tests.password,
                      bound: UInt64? = nil, clock: FixtureBSTBClock = FixtureBSTBClock(),
                      identity: BSTXCodec.Context? = nil, revalidate: () throws -> Void = {}, observedRead: (Int) -> Void = { _ in }) throws -> BSTBCodec.Receipt {
        var offset = 0
        return try BSTBCodec.open(containerBytes: bound ?? UInt64(bytes.count), passwordUTF8: password,
            expectedBackup: expected, writer: stage, context: identity ?? context(clock), revalidate: revalidate) { length in
            let end = min(offset + min(length, 75_379), bytes.count)
            let result = Data(bytes[offset..<end])
            offset = end
            observedRead(offset)
            return result
        }
    }

    private var reportRoot: URL? {
        ProcessInfo.processInfo.environment["BYSTORE_BSTB_TEST_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath()
        }
    }

    private static let password = Data("bstb-fixture-password".utf8)

    private func expect(_ code: FailureCode, _ work: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { error in
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                XCTAssertFalse(diagnostic.contains("bstb-fixture-password"), file: file, line: line)
                XCTAssertFalse(diagnostic.contains("sensitive-bstb-payload"), file: file, line: line)
            }
        }
    }
}

private func context(_ clock: FixtureBSTBClock = FixtureBSTBClock()) throws -> BSTXCodec.Context {
    let identity = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
    return try BSTXCodec.Context(operation: identity, scope: Scope(installationID: .init(UUID())),
                                 deadline: .init(instant: .init(uptimeNanoseconds: 20)), clock: clock)
}

private func testFailure(_ code: FailureCode, context: BSTXCodec.Context) -> Failure {
    Failure(classification: .init(domain: .security, code: code, phase: .validating, retry: .never,
        effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
        attemptID: context.operation.attemptID, scope: context.scope)
}

private func backupID(manifest: Data) throws -> BackupID {
    try BackupID(recordID: .init(UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8, 5))),
                 manifestDigest: .init(digest: digest(manifest)))
}

private func digest(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
    try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
}

private func makeStage(_ parent: URL, bytes: UInt64 = 0,
                       fault: (@Sendable (ArchiveStageFaultPoint, URL) -> Bool)? = nil) throws -> ArchiveStageWriter {
    try ArchiveStageWriter(parentURL: parent, id: UUID(), requiredBytes: bytes, fault: fault)
}

private func fileSize(_ url: URL) throws -> UInt64 {
    try UInt64(XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize))
}

private func makeZIP(manifest: Data, contents: Data) throws -> Data {
    let archive = try Archive(accessMode: .create)
    for (name, data) in [("manifest.json", manifest), ("App/Documents/fixture", contents)] {
        try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count),
                             modificationDate: Date(timeIntervalSince1970: 1_600_000_000)) { offset, size in
            let start = Int(offset)
            return Data(data[start..<(start + size)])
        }
    }
    return try XCTUnwrap(archive.data)
}

private final class FixtureBSTBClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 10

    func expire() { lock.withLock { value = 20 } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
}
