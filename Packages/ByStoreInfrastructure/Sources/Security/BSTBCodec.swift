import ByStoreDomain
import CryptoKit
import Foundation

/// BSTB v1 under an exclusive M12 staging reservation. The owner supplies a
/// bounded read from its protected input and holds the ArchiveStageWriter.
/// M08 verifies the authenticated ZIP and its manifest before M12 can publish it.
enum BSTBCodec {
    static let chunkBytes = 1_048_576
    static let maximumZIPBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    static let maximumContainerBytes = maximumZIPBytes + 65 * 1_024 * 1_024
    static let headerBytes = 30
    static let encryptedName = "backup.bstb"
    static let candidateName = "candidate.zip"

    private static let maximumMetadataBytes = 64 * 1_024 * 1_024
    private static let frameOverhead: UInt64 = 24
    private static let magic = Data("BSTB".utf8)

    struct Receipt: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let operation: OperationIdentity
        let scope: Scope
        let stageID: UUID
        let backup: BackupID
        let archiveDigest: ByStoreDomain.SHA256Digest
        let plaintextBytes: UInt64
        let frameCount: UInt32

        var description: String { "BSTBCodec.Receipt(<redacted>)" }
        var debugDescription: String { description }
    }

    private struct Header {
        let bytes: Data
        let total: UInt64
        let frames: UInt32
        let noncePrefix: Data

        var digest: Data { Data(SHA256.hash(data: bytes)) }

        func length(of index: UInt32) -> Int {
            Int(min(UInt64(chunkBytes), total - UInt64(index) * UInt64(chunkBytes)))
        }

        func nonce(_ index: UInt32) throws -> AES.GCM.Nonce {
            try AES.GCM.Nonce(data: noncePrefix + integerBytes(index))
        }

        func authenticationData(index: UInt32, length: Int, headerDigest: Data, manifestDigest: Data) -> Data {
            var bytes = headerDigest
            bytes.append(manifestDigest)
            bytes.append(integerBytes(index))
            bytes.append(integerBytes(UInt32(length)))
            bytes.append(index + 1 == frames ? 1 : 0)
            return bytes
        }
    }

    /// The caller retains the stage on an error and may discard it through the
    /// existing writer. Only a returned receipt describes a complete output.
    static func seal(
        plaintextBytes: UInt64, backup: BackupID, passwordUTF8: Data, writer: ArchiveStageWriter,
        context: BSTXCodec.Context, revalidate: () throws -> Void, read: (Int) throws -> Data
    ) throws -> Receipt {
        func check() throws { try checkpoint(context, revalidate: revalidate) }
        do {
            try check()
            guard (1...maximumZIPBytes).contains(plaintextBytes) else { throw failure(.invalidInput, context) }
            let prefix = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0.prefix(8)) }
            let count = frames(for: plaintextBytes)
            let header = Header(bytes: magic + integerBytes(UInt16(1)) + integerBytes(UInt32(chunkBytes))
                + integerBytes(plaintextBytes) + integerBytes(count) + prefix,
                total: plaintextBytes, frames: count, noncePrefix: prefix)
            let publicDigest = header.digest
            let key = SymmetricKey(size: .bits256)
            let manifest = Data(backup.manifestDigest.digest.bytes)
            let metadata = try BSTXCodec.seal(.backupKeyMetadata(.init(
                dataKey: key, headerDigest: try ByStoreDomain.SHA256Digest(bytes: publicDigest), backup: backup
            )), passwordUTF8: passwordUTF8, context: context)
            guard metadata.count <= maximumMetadataBytes,
                  containerLength(header, metadata: metadata.count) <= maximumContainerBytes else {
                throw failure(.invalidInput, context)
            }
            var input = BoundedReader(remaining: plaintextBytes)
            var digest = SHA256()
            try check()
            try writer.protect()
            try writer.file(encryptedName, executable: false) { descriptor in
                try ArchiveStageWriter.writeAll(header.bytes, to: descriptor, checkpoint: check)
                try ArchiveStageWriter.writeAll(integerBytes(UInt32(metadata.count)), to: descriptor, checkpoint: check)
                try ArchiveStageWriter.writeAll(metadata, to: descriptor, checkpoint: check)
                for index in 0..<header.frames {
                    let length = header.length(of: index)
                    var clear = try input.exact(length, context: context, check: check, read: read)
                    defer { clear.resetBytes(in: clear.startIndex..<clear.endIndex) }
                    digest.update(data: clear)
                    let aad = header.authenticationData(index: index, length: length,
                                                        headerDigest: publicDigest, manifestDigest: manifest)
                    try check()
                    let box = try AES.GCM.seal(clear, using: key, nonce: header.nonce(index), authenticating: aad)
                    try ArchiveStageWriter.writeAll(integerBytes(index), to: descriptor, checkpoint: check)
                    try ArchiveStageWriter.writeAll(integerBytes(UInt32(length)), to: descriptor, checkpoint: check)
                    try ArchiveStageWriter.writeAll(box.ciphertext, to: descriptor, checkpoint: check)
                    try ArchiveStageWriter.writeAll(box.tag, to: descriptor, checkpoint: check)
                }
                try input.requireEnd(context: context, check: check, read: read)
            }
            try writer.seal(checkpoint: check)
            try check()
            return try receipt(backup, digest: digest, header: header, writer: writer, context: context)
        } catch {
            throw normalize(error, context)
        }
    }

    /// Checks the exact header and authenticated key metadata before staging any
    /// plaintext. The receipt binds the candidate bytes for the M08 read lease.
    static func open(
        containerBytes: UInt64, passwordUTF8: Data, expectedBackup: BackupID?, writer: ArchiveStageWriter,
        context: BSTXCodec.Context, revalidate: () throws -> Void, read: (Int) throws -> Data
    ) throws -> Receipt {
        func check() throws { try checkpoint(context, revalidate: revalidate) }
        do {
            try check()
            guard containerBytes <= maximumContainerBytes, containerBytes >= UInt64(headerBytes + 4)
            else { throw failure(.invalidInput, context) }
            var input = BoundedReader(remaining: containerBytes)
            let header = try parseHeader(try input.exact(headerBytes, context: context, check: check, read: read), context: context)
            let metadataCount = Int(integer(try input.exact(4, context: context, check: check, read: read)))
            guard (BSTXCodec.headerBytes + BSTXCodec.tagBytes...maximumMetadataBytes).contains(metadataCount),
                  containerLength(header, metadata: metadataCount) == containerBytes else {
                throw failure(.invalidInput, context)
            }
            let envelope = try input.exact(metadataCount, context: context, check: check, read: read)
            let publicDigest = header.digest
            guard case .backupKeyMetadata(let metadata) = try BSTXCodec.openPayload(
                envelope, expectedKind: .backupKeyMetadata, passwordUTF8: passwordUTF8, context: context
            ), metadata.headerDigest.bytes.elementsEqual(publicDigest) else {
                throw failure(.integrityFailure, context)
            }
            if let expectedBackup, expectedBackup != metadata.backup { throw failure(.staleGeneration, context) }
            let manifest = Data(metadata.backup.manifestDigest.digest.bytes)
            var digest = SHA256()
            try check()
            try writer.protect()
            try writer.file(candidateName, executable: false) { descriptor in
                for index in 0..<header.frames {
                    let length = header.length(of: index)
                    let fields = try input.exact(8, context: context, check: check, read: read)
                    guard integer(fields.prefix(4)) == UInt64(index), integer(fields.suffix(4)) == UInt64(length) else {
                        throw failure(.integrityFailure, context)
                    }
                    let ciphertext = try input.exact(length, context: context, check: check, read: read)
                    let tag = try input.exact(BSTXCodec.tagBytes, context: context, check: check, read: read)
                    let aad = header.authenticationData(index: index, length: length,
                                                        headerDigest: publicDigest, manifestDigest: manifest)
                    try check()
                    var clear: Data
                    do {
                        let box = try AES.GCM.SealedBox(nonce: header.nonce(index), ciphertext: ciphertext, tag: tag)
                        clear = try AES.GCM.open(box, using: metadata.dataKey, authenticating: aad)
                    } catch {
                        throw failure(.integrityFailure, context)
                    }
                    defer { clear.resetBytes(in: clear.startIndex..<clear.endIndex) }
                    digest.update(data: clear)
                    try ArchiveStageWriter.writeAll(clear, to: descriptor, checkpoint: check)
                }
                try input.requireEnd(context: context, check: check, read: read)
            }
            try writer.seal(checkpoint: check)
            try check()
            return try receipt(metadata.backup, digest: digest, header: header, writer: writer, context: context)
        } catch {
            throw normalize(error, context)
        }
    }

    private struct BoundedReader {
        var remaining: UInt64

        mutating func exact(
            _ size: Int, context: BSTXCodec.Context, check: () throws -> Void, read: (Int) throws -> Data
        ) throws -> Data {
            guard size >= 0, UInt64(size) <= remaining else { throw failure(.integrityFailure, context) }
            var result = Data()
            result.reserveCapacity(size)
            while result.count < size {
                try check()
                let requested = min(size - result.count, chunkBytes)
                let bytes = try read(requested)
                guard !bytes.isEmpty, bytes.count <= requested else { throw failure(.integrityFailure, context) }
                result.append(bytes)
            }
            remaining -= UInt64(size)
            return result
        }

        borrowing func requireEnd(
            context: BSTXCodec.Context, check: () throws -> Void, read: (Int) throws -> Data
        ) throws {
            try check()
            guard remaining == 0, try read(1).isEmpty else { throw failure(.integrityFailure, context) }
        }
    }

    private static func parseHeader(_ bytes: Data, context: BSTXCodec.Context) throws -> Header {
        guard bytes.count == headerBytes, bytes.prefix(4) == magic,
              integer(bytes[4..<6]) == 1, integer(bytes[6..<10]) == UInt64(chunkBytes) else {
            throw failure(.invalidInput, context)
        }
        let total = integer(bytes[10..<18])
        let count = integer(bytes[18..<22])
        guard (1...maximumZIPBytes).contains(total), count == UInt64(frames(for: total)) else {
            throw failure(.invalidInput, context)
        }
        return Header(bytes: bytes, total: total, frames: UInt32(count), noncePrefix: Data(bytes[22..<30]))
    }

    private static func frames(for total: UInt64) -> UInt32 {
        UInt32((total - 1) / UInt64(chunkBytes) + 1)
    }

    private static func containerLength(_ header: Header, metadata: Int) -> UInt64 {
        UInt64(headerBytes + 4 + metadata) + header.total + UInt64(header.frames) * frameOverhead
    }

    private static func integerBytes<Value: FixedWidthInteger>(_ value: Value) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func integer(_ bytes: Data) -> UInt64 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func receipt(
        _ backup: BackupID, digest: SHA256, header: Header, writer: ArchiveStageWriter, context: BSTXCodec.Context
    ) throws -> Receipt {
        try Receipt(operation: context.operation, scope: context.scope, stageID: writer.id, backup: backup,
                    archiveDigest: ByStoreDomain.SHA256Digest(bytes: Data(digest.finalize())),
                    plaintextBytes: header.total, frameCount: header.frames)
    }

    private static func checkpoint(_ context: BSTXCodec.Context, revalidate: () throws -> Void) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        guard !context.deadline.isExpired(at: context.clock.now()) else { throw failure(.deadlineExceeded, context) }
        try revalidate()
    }

    private static func normalize(_ error: Error, _ context: BSTXCodec.Context) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is CancellationError { return failure(.cancelled, context) }
        return failure(.persistenceFailure, context)
    }

    private static func failure(_ code: FailureCode, _ context: BSTXCodec.Context) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .security,
            code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
