import ByStoreDomain
import CryptoKit
import Foundation
import ZIPFoundation

/// Admits an exact pair of images in an M17-protected package. M04 owns the current permit.
public struct ADICandidateStaging: Sendable {
    public enum Origin: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case remoteODA(approvedChannel: String)
        case protectedImport(approvedOrigin: String)

        public var description: String { "ADICandidateStaging.Origin(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Act: Hashable, Sendable { case stage, borrow }
    public enum Status: Hashable, Sendable { case current, withdrawn }

    public enum Trust: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case authenticatedReleaseKey(Data)
        case independentlyPinnedManifest(ByStoreDomain.SHA256Digest)

        public var description: String { "ADICandidateStaging.Trust(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct FileIdentity: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let byteCount: UInt64
        public let digest: ByStoreDomain.SHA256Digest

        public init(byteCount: UInt64, digest: ByStoreDomain.SHA256Digest) {
            self.byteCount = byteCount
            self.digest = digest
        }

        public var description: String { "ADICandidateStaging.FileIdentity(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Image: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let name: String
        public let file: FileIdentity

        public init(name: String, file: FileIdentity) {
            self.name = name
            self.file = file
        }

        public var description: String { "ADICandidateStaging.Image(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Manifest: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let schema: UInt8
        public let origin: Origin
        public let release: UInt64
        public let identifier: Data
        public let package: FileIdentity
        public let images: [Image]

        public init(origin: Origin, release: UInt64, identifier: Data, package: FileIdentity, images: [Image]) {
            self.schema = 1
            self.origin = origin
            self.release = release
            self.identifier = identifier
            self.package = package
            self.images = images
        }

        public func canonicalEncoding() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }

        public var description: String { "ADICandidateStaging.Manifest(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The reviewed profile pins the version, release origin, package and both independently reviewed images.
    public struct Permit: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let scope: ProviderScope
        public let generations: ContextGenerations
        public let rootID: UUID
        public let origin: Origin
        public let release: UInt64
        public let minimumRelease: UInt64
        public let identifier: Data
        public let package: FileIdentity
        public let images: [Image]
        public let trust: Trust
        public let acts: Set<Act>
        public let status: Status
        public let deadline: MonotonicDeadline

        public init(scope: ProviderScope, generations: ContextGenerations, rootID: UUID, origin: Origin, release: UInt64,
                    minimumRelease: UInt64, identifier: Data, package: FileIdentity, images: [Image], trust: Trust,
                    acts: Set<Act>, status: Status, deadline: MonotonicDeadline) {
            self.scope = scope
            self.generations = generations
            self.rootID = rootID
            self.origin = origin
            self.release = release
            self.minimumRelease = minimumRelease
            self.identifier = identifier
            self.package = package
            self.images = images
            self.trust = trust
            self.acts = acts
            self.status = status
            self.deadline = deadline
        }

        public var description: String { "ADICandidateStaging.Permit(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Evidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case signedManifest(Data, signature: Data)
        case pinnedManifest(Data)

        public var description: String { "ADICandidateStaging.Evidence(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Keeps the archive in the owning protected store. Members resolve only through a fresh authorized read.
    public struct Candidate: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let manifest: Manifest
        public let file: ProtectedFileReference
        public let scope: ProviderScope
        fileprivate let permit: Permit
        fileprivate let evidence: Evidence

        public var description: String { "ADICandidateStaging.Candidate(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Current = @Sendable (ProviderScope) async throws -> Permit
    private typealias Read = @Sendable (ProtectedFileReadLease, FileScope,
        @Sendable (UnsafeRawBufferPointer) throws -> Void) async throws -> Void

    static let maximumManifestBytes = 4_096
    static let maximumImageBytes: UInt64 = 32_768
    static let maximumPackageBytes: UInt64 = 2 * maximumImageBytes + 4_096

    private let read: Read
    private let current: Current
    private let clock: any MonotonicClock

    public init(files: ProtectedFileStore, current: @escaping Current, clock: any MonotonicClock) {
        self.current = current
        self.clock = clock
        read = { lease, capability, body in
            try await files.withBorrowedFile(lease, authorization: capability, using: body)
        }
    }

    public func stage(_ evidence: Evidence, from lease: ProtectedFileReadLease, capability: FileScope,
                      scope: ProviderScope) async throws -> Candidate {
        let permit = try await approved(.stage, lease: lease, capability: capability, scope: scope)
        let manifest = try authenticate(evidence, using: permit, file: lease.file)
        _ = try await verifiedImages(lease, capability: capability, permit: permit, manifest: manifest)
        guard try await approved(.stage, lease: lease, capability: capability, scope: scope) == permit else {
            throw failure(.staleGeneration, lease.file)
        }
        return Candidate(manifest: manifest, file: lease.file, scope: scope, permit: permit, evidence: evidence)
    }

    /// Inspection never calls the emulator. Native use, if separately authorized, occurs outside this boundary.
    public func withVerifiedImages<Value: Sendable>(
        _ candidate: Candidate, from lease: ProtectedFileReadLease, capability: FileScope,
        using body: @Sendable (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Value
    ) async throws -> Value {
        guard lease.file == candidate.file else { throw failure(.staleGeneration, lease.file) }
        let permit = try await approved(.borrow, lease: lease, capability: capability, scope: candidate.scope)
        guard permit == candidate.permit else { throw failure(.staleGeneration, lease.file) }
        let manifest = try authenticate(candidate.evidence, using: permit, file: lease.file)
        guard manifest == candidate.manifest else { throw failure(.integrityFailure, lease.file) }
        let pair = try await verifiedImages(lease, capability: capability, permit: permit, manifest: manifest)
        guard try await approved(.borrow, lease: lease, capability: capability, scope: candidate.scope) == permit else {
            throw failure(.staleGeneration, lease.file)
        }
        try checkTime(lease, permit: permit)
        return try pair.first.withUnsafeBytes { a in try pair.second.withUnsafeBytes { b in try body(a, b) } }
    }

    private func approved(_ act: Act, lease: ProtectedFileReadLease, capability: FileScope,
                          scope: ProviderScope) async throws -> Permit {
        let file = lease.file
        if Task.isCancelled { throw failure(.cancelled, file) }
        guard !lease.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, file) }
        try scope.validate(operation: file.operation)
        guard file.owner == .anisette, file.scope == (try scope.protectedStorageScope()),
              (1...Self.maximumPackageBytes).contains(file.byteCount) else { throw failure(.invalidInput, file) }
        try capability.validate(action: .read, owner: file.owner, operation: file.operation, scope: file.scope,
                                generations: file.generations, at: clock.now())
        guard capability.rootID == file.rootID else { throw failure(.userRejected, file) }
        let permit: Permit
        do {
            permit = try await current(scope)
        } catch is CancellationError {
            throw failure(.cancelled, file)
        } catch let problem as Failure {
            throw problem
        } catch {
            throw failure(.unavailable, file)
        }
        try checkTime(lease, permit: permit)
        guard permit.scope == scope, permit.generations == file.generations, permit.rootID == file.rootID else {
            throw failure(.staleGeneration, file)
        }
        guard permit.status == .current, permit.acts.contains(act) else { throw failure(.userRejected, file) }
        return permit
    }

    private func authenticate(_ evidence: Evidence, using permit: Permit, file: ProtectedFileReference) throws -> Manifest {
        let data: Data
        switch (evidence, permit.trust) {
        case (.signedManifest(let bytes, let signature), .authenticatedReleaseKey(let key)):
            guard (1...Self.maximumManifestBytes).contains(bytes.count), signature.count == 64, key.count == 32,
                  let releaseKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
                  releaseKey.isValidSignature(signature, for: bytes) else { throw failure(.integrityFailure, file) }
            data = bytes
        case (.pinnedManifest(let bytes), .independentlyPinnedManifest(let digest)):
            guard (1...Self.maximumManifestBytes).contains(bytes.count), try Self.digest(bytes) == digest else {
                throw failure(.integrityFailure, file)
            }
            data = bytes
        default:
            throw failure(.userRejected, file)
        }

        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data), manifest.schema == 1,
              try manifest.canonicalEncoding() == data else { throw failure(.invalidInput, file) }
        guard validOrigin(manifest.origin), manifest.origin == permit.origin, manifest.release > 0,
              manifest.release == permit.release, manifest.release >= permit.minimumRelease else {
            throw failure(.userRejected, file)
        }
        guard manifest.identifier.count == 16, manifest.identifier == permit.identifier, manifest.images.count == 2, manifest.images == permit.images,
              Set(manifest.images.map(\.name)).count == 2,
              manifest.images.allSatisfy({ (1...Self.maximumImageBytes).contains($0.file.byteCount)
                  && (try? SanitizedFileName($0.name)) != nil }),
              manifest.package == permit.package, manifest.package.byteCount == file.byteCount,
              manifest.package.digest == file.digest else { throw failure(.integrityFailure, file) }
        return manifest
    }

    private func validOrigin(_ origin: Origin) -> Bool {
        let label: String
        switch origin {
        case .remoteODA(let approvedChannel):
            guard let url = URL(string: approvedChannel), url.scheme?.lowercased() == "https",
                  (try? ProviderEndpoint(url: url)) != nil else { return false }
            label = approvedChannel
        case .protectedImport(let approvedOrigin): label = approvedOrigin
        }
        return (1...256).contains(label.utf8.count) && !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func verifiedImages(_ lease: ProtectedFileReadLease, capability: FileScope,
                                permit: Permit, manifest: Manifest) async throws -> ImagePair {
        let capture = ADIImageCapture()
        do {
            try await read(lease, capability) { bytes in
                do {
                    try checkTime(lease, permit: permit)
                    let pair = try unpack(bytes, manifest: manifest) { try checkTime(lease, permit: permit) }
                    try capture.store(pair)
                } catch is ZIPPreflightError {
                    // Preserve a definitive parsing rejection through M17's protected read boundary.
                    throw failure(.integrityFailure, lease.file)
                }
            }
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled, lease.file)
        } catch {
            throw failure(.unavailable, lease.file)
        }
        guard let pair = capture.value else { throw failure(.integrityFailure, lease.file) }
        return pair
    }

    private func unpack(_ bytes: UnsafeRawBufferPointer, manifest: Manifest,
                        checkpoint: @escaping () throws -> Void) throws -> ImagePair {
        let maxExpanded = 2 * Self.maximumImageBytes
        let policy = try ArchivePolicy(compressedInputBytes: Self.maximumPackageBytes,
            singleEntryExpandedBytes: Self.maximumImageBytes, totalExpandedBytes: maxExpanded, entryCount: 2,
            pathUTF8Bytes: 255, pathDepth: 1, expansionRatio: 100, streamingBufferBytes: 4_096)
        guard UInt64(bytes.count) == manifest.package.byteCount, let address = bytes.baseAddress else {
            throw ZIPPreflightError.malformed
        }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: address), count: bytes.count, deallocator: .none)
        guard try Self.digest(data) == manifest.package.digest else { throw ZIPPreflightError.checksum }
        let checked = try ZIPArchivePreflight(bytes: bytes, policy: policy, checkpoint: checkpoint).scan()
        guard checked.count == 2, checked.allSatisfy({ $0.kind == .file }),
              Set(checked.map(\.path)) == Set(manifest.images.map(\.name)) else { throw ZIPPreflightError.invalidPath }

        do {
            let archive = try Archive(data: data, accessMode: .read)
            let entries = Array(archive)
            guard entries.count == checked.count else { throw ZIPPreflightError.malformed }
            for (entry, member) in zip(entries, checked) {
                guard entry.path == member.path, entry.type == .file, entry.uncompressedSize == member.expanded,
                      entry.compressedSize == member.compressed.count, entry.checksum == member.crc else {
                    throw ZIPPreflightError.malformed
                }
            }

            var verified: [Data] = []
            for image in manifest.images {
                try checkpoint()
                guard let entry = entries.first(where: { $0.path == image.name }),
                      entry.uncompressedSize == Int(image.file.byteCount) else { throw ZIPPreflightError.malformed }
                var contents = Data()
                let checksum = try archive.extract(entry, bufferSize: Int(policy.streamingBufferBytes)) { chunk in
                    try checkpoint()
                    guard chunk.count <= Int(image.file.byteCount) - contents.count else { throw ZIPPreflightError.exceedsPolicy }
                    contents.append(chunk)
                }
                guard checksum == entry.checksum, UInt64(contents.count) == image.file.byteCount,
                      try Self.digest(contents) == image.file.digest, ADIImageLayout.valid(contents) else {
                    throw ZIPPreflightError.checksum
                }
                verified.append(contents)
            }
            return ImagePair(first: verified[0], second: verified[1])
        } catch let problem as Failure {
            throw problem
        } catch {
            throw ZIPPreflightError.malformed
        }
    }

    private static func digest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(CryptoKit.SHA256.hash(data: data)))
    }

    private func checkTime(_ lease: ProtectedFileReadLease, permit: Permit) throws {
        if Task.isCancelled { throw failure(.cancelled, lease.file) }
        let now = clock.now()
        guard !lease.deadline.isExpired(at: now), !permit.deadline.isExpired(at: now) else {
            throw failure(.deadlineExceeded, lease.file)
        }
    }

    private func failure(_ code: FailureCode, _ file: ProtectedFileReference) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelled ? .cancellation : .security, code: code,
            phase: .validating, retry: cancelled || code == .staleGeneration ? .newAttempt : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: cancelled || code == .staleGeneration ? .startNewAttempt : .none),
            operationID: file.operation.operationID, attemptID: file.operation.attemptID, scope: file.scope)
    }
}

private struct ImagePair: Sendable {
    let first: Data
    let second: Data
}

private final class ADIImageCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var pair: ImagePair?

    var value: ImagePair? { lock.withLock { pair } }
    func store(_ candidate: ImagePair) throws {
        try lock.withLock {
            guard pair == nil else { throw ZIPPreflightError.malformed }
            pair = candidate
        }
    }
}

/// Preliminary ELF inspection for the reviewed AArch64 pair. The exact image digests bind the
/// independent symbol and layout review. Execution has a separate loader and admission step.
private enum ADIImageLayout {
    static func valid(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard buffer.count >= 64, Array(buffer.prefix(7)) == [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1],
                  u16(buffer, 16) == 3, u16(buffer, 18) == 183,
                  u32(buffer, 20) == 1, u32(buffer, 48) == 0,
                  u16(buffer, 52) == 64, u16(buffer, 54) == 56, u16(buffer, 58) == 64 else { return false }
            let programCount = Int(u16(buffer, 56))
            let sectionCount = Int(u16(buffer, 60))
            guard (1...16).contains(programCount), (1...64).contains(sectionCount),
                  u16(buffer, 62) < sectionCount,
                  let programs = range(start: u64(buffer, 32), length: UInt64(programCount * 56), within: buffer.count),
                  let sections = range(start: u64(buffer, 40), length: UInt64(sectionCount * 64), within: buffer.count)
            else { return false }

            var loads: [(span: Range<UInt64>, flags: UInt32)] = []
            for offset in stride(from: programs.lowerBound, to: programs.upperBound, by: 56) {
                let kind = u32(buffer, offset)
                let flags = u32(buffer, offset + 4)
                if kind == 3 || (kind == 0x6474e551 && flags & 1 != 0) { return false }
                guard kind == 1 else { continue }
                let file = u64(buffer, offset + 8)
                let virtual = u64(buffer, offset + 16)
                let fileLength = u64(buffer, offset + 32)
                let length = u64(buffer, offset + 40)
                let alignment = u64(buffer, offset + 48)
                let (end, overflow) = virtual.addingReportingOverflow(length)
                guard [4, 5, 6].contains(flags), !overflow, length > 0, fileLength <= length,
                      end <= ADICandidateStaging.maximumImageBytes,
                      alignment > 0, alignment.nonzeroBitCount == 1, virtual % alignment == file % alignment,
                      range(start: file, length: fileLength, within: buffer.count) != nil,
                      !loads.contains(where: { $0.span.overlaps(virtual..<end) }) else { return false }
                loads.append((virtual..<end, flags))
            }
            guard loads.contains(where: { $0.flags == 5 }) else { return false }
            let entry = u64(buffer, 24)
            guard entry == 0 || loads.contains(where: { $0.flags == 5 && $0.span.contains(entry) }) else { return false }

            for offset in stride(from: sections.lowerBound, to: sections.upperBound, by: 64) {
                let kind = u32(buffer, offset + 4)
                if kind == 9 || kind == 19 { return false }
                guard kind == 4 else { continue }
                let length = u64(buffer, offset + 32)
                let linkedTable = Int(u32(buffer, offset + 40))
                guard u64(buffer, offset + 56) == 24, length % 24 == 0, length <= 24 * 12,
                      linkedTable < sectionCount,
                      let relocations = range(start: u64(buffer, offset + 24), length: length, within: buffer.count)
                else { return false }
                let symbols = sections.lowerBound + 64 * linkedTable
                let symbolKind = u32(buffer, symbols + 4)
                let symbolLength = u64(buffer, symbols + 32)
                guard [2, 11].contains(symbolKind), u64(buffer, symbols + 56) == 24, symbolLength % 24 == 0,
                      range(start: u64(buffer, symbols + 24), length: symbolLength, within: buffer.count) != nil
                else { return false }
                for row in stride(from: relocations.lowerBound, to: relocations.upperBound, by: 24) {
                    let target = u64(buffer, row)
                    let info = u64(buffer, row + 8)
                    let type = UInt32(truncatingIfNeeded: info)
                    guard [257, 1025, 1026, 1027].contains(type), info >> 32 < symbolLength / 24,
                          target % 8 == 0, loads.contains(where: { load in
                              load.flags == 6 && load.span.contains(target) && load.span.upperBound - target >= 8
                          }) else { return false }
                }
            }
            return true
        }
    }

    private static func range(start: UInt64, length: UInt64, within count: Int) -> Range<Int>? {
        guard start <= UInt64(count), length <= UInt64(count) - start else { return nil }
        return Int(start)..<Int(start + length)
    }

    private static func u16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt16 {
        UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    private static func u32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func u64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64 {
        UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }
}
