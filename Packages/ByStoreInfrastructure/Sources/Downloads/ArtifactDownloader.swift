@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Darwin
import Dispatch
import Foundation

/// A short-lived byte lender for the existing M17 file writer. Only an exact reference
/// issued by the acquisition adapter may borrow its private candidate.
public final class ArtifactAcquisitionSources: ProtectedFileSourceAccess, @unchecked Sendable {
    private struct Entry {
        let artifact: ArtifactRef
        let authorization: FileScope
        let writer: ArchiveStageWriter
    }
    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private let other: (any ProtectedFileSourceAccess)?

    public init(other: (any ProtectedFileSourceAccess)? = nil) { self.other = other }

    func register(_ artifact: ArtifactRef, authorization: FileScope, writer: ArchiveStageWriter) {
        lock.withLock {
            entries[artifact.storageReferenceID] = Entry(artifact: artifact, authorization: authorization, writer: writer)
        }
    }

    func release(_ artifact: ArtifactRef) {
        lock.withLock { _ = entries.removeValue(forKey: artifact.storageReferenceID) }
    }

    public func withProtectedFileSource(
        _ source: ProtectedFileSource, authorization: FileScope, using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        if case .artifact(let artifact) = source {
            // Hold the registration until the synchronous borrower releases the mapping.
            let supplied = try lock.withLock {
                guard let entry = entries[artifact.storageReferenceID] else { return false }
                guard entry.artifact == artifact, entry.authorization == authorization else {
                    throw ArchiveStageIOError.changedObject
                }
                try entry.writer.verifyRoot()
                try withAcquisitionBytes(entry.writer.url.appendingPathComponent("input"), limit: artifact.byteCount) {
                    guard UInt64($0.count) == artifact.byteCount else { throw ArchiveStageIOError.changedObject }
                    try body($0)
                }
                return true
            }
            if supplied { return }
        }
        guard let other else { throw ArchiveStageIOError.changedObject }
        try other.withProtectedFileSource(source, authorization: authorization, using: body)
    }
}

/// Infrastructure for P10 acquisition. App composition supplies its protected M17 root,
/// registered picker selection resolver and the existing archive and ownership adapters.
public actor ArtifactDownloader {
    public typealias Selection = @Sendable (UUID, OperationIdentity, Scope, ContextGenerations) async throws -> URL

    private let repository: ArtifactsRepository
    private let files: ProtectedFileStore
    private let sources: ArtifactAcquisitionSources
    private let archives: ConfinedArchiveAdapter
    private let rootID: UUID
    private let stageParent: URL
    private let clock: any MonotonicClock
    private let selection: Selection
    private let beginAccess: @Sendable (URL) -> Bool
    private let endAccess: @Sendable (URL) -> Void
    private let protocolClasses: [AnyClass]
    private let diskLane = DispatchQueue(label: "com.bystore.artifact-acquisition")
    private var running = false

    private enum CaptureKind: String, Sendable {
        case application = "ipa"
        case dependency = "declared-dependency"
        case catalogScreenshot = "catalog-screenshot"
    }

    public init(
        repository: ArtifactsRepository, files: ProtectedFileStore, sources: ArtifactAcquisitionSources,
        archives: ConfinedArchiveAdapter, rootID: UUID, stageParent: URL, clock: any MonotonicClock,
        selection: @escaping Selection
    ) {
        self.init(repository: repository, files: files, sources: sources, archives: archives, rootID: rootID,
                  stageParent: stageParent, clock: clock, selection: selection, protocolClasses: [],
                  beginAccess: { $0.startAccessingSecurityScopedResource() },
                  endAccess: { $0.stopAccessingSecurityScopedResource() })
    }

    init(
        repository: ArtifactsRepository, files: ProtectedFileStore, sources: ArtifactAcquisitionSources,
        archives: ConfinedArchiveAdapter, rootID: UUID, stageParent: URL, clock: any MonotonicClock,
        selection: @escaping Selection, protocolClasses: [AnyClass],
        beginAccess: @escaping @Sendable (URL) -> Bool, endAccess: @escaping @Sendable (URL) -> Void
    ) {
        self.repository = repository
        self.files = files
        self.sources = sources
        self.archives = archives
        self.rootID = rootID
        self.stageParent = stageParent
        self.clock = clock
        self.selection = selection
        self.protocolClasses = protocolClasses
        self.beginAccess = beginAccess
        self.endAccess = endAccess
    }

    public func capture(
        _ input: AcquisitionSpec, policy: AcquisitionPolicy, archive: ArchivePolicy, expected: StoreRevision,
        revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease {
        try await capture(input, policy: policy, archive: archive, expected: expected,
                          kind: .application, revalidate: revalidate)
    }

    /// The same bounded transfer and protected writer admit an allowlisted declaration's
    /// individual bytes. This path does not interpret them as an application archive.
    public func captureDependency(
        _ input: AcquisitionSpec, policy: AcquisitionPolicy, expected: StoreRevision,
        revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease {
        guard case .remote = input.source else { throw acquisitionFailure(.invalidInput, input) }
        return try await capture(input, policy: policy, archive: ArchivePolicy(compressedInputBytes: policy.maximumCompressedBytes),
                                 expected: expected, kind: .dependency, revalidate: revalidate)
    }

    /// Admit a complete image through the existing M08 writer only after bounded decoding.
    public func captureCatalogScreenshot(
        _ input: AcquisitionSpec, policy: AcquisitionPolicy, expected: StoreRevision,
        revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease {
        guard case .remote = input.source, input.scope.sourceID != nil, input.releaseID == nil else {
            throw acquisitionFailure(.invalidInput, input)
        }
        guard expected.scope == input.scope, expected.generations == input.generations else {
            throw acquisitionFailure(.staleGeneration, input)
        }
        let limit = min(policy.maximumCompressedBytes, UInt64(CatalogDecodedImage.maximumBytes))
        return try await capture(input, policy: policy, archive: ArchivePolicy(compressedInputBytes: limit),
                                 expected: expected, kind: .catalogScreenshot, revalidate: revalidate)
    }

    private func capture(
        _ input: AcquisitionSpec, policy: AcquisitionPolicy, archive: ArchivePolicy, expected: StoreRevision,
        kind captureKind: CaptureKind, revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease {
        guard !running else { throw acquisitionFailure(.unavailable, input) }
        running = true
        defer { running = false }
        let startedAt = clock.now()
        let deadline = MonotonicDeadline(instant: min(input.deadline.instant,
            try startedAt.advanced(byNanoseconds: policy.maximumElapsedNanoseconds)))
        let check: @Sendable () throws -> Void = { [clock] in
            try input.validate(policy: policy, operation: input.operation, scope: input.scope,
                               generations: input.generations, at: clock.now())
            guard !deadline.isExpired(at: clock.now()) else { throw acquisitionFailure(.deadlineExceeded, input) }
        }
        let limit = min(policy.maximumCompressedBytes, archive.compressedInputBytes)
        guard input.expectedByteCount.map({ $0 <= limit }) ?? true else { throw acquisitionFailure(.invalidInput, input) }
        try check()
        try await revalidate()
        try check()

        let writer: ArchiveStageWriter
        do {
            writer = try ArchiveStageWriter(parentURL: stageParent, id: input.operation.attemptID.rawValue, requiredBytes: input.expectedByteCount ?? 0,
                                            fault: nil)
        } catch { throw acquisitionFailure(.persistenceFailure, input) }
        var candidate: ProtectedFileReference?
        var publicationStarted = false
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: input.operation, scope: input.scope,
            generations: input.generations, allowedActions: [.write, .rename, .read, .delete], deadline: deadline)
        do {
            try writer.protect()
            let kind: String
            switch input.source {
            case .localSelection(let id):
                let url = try await selection(id, input.operation, input.scope, input.generations)
                try await revalidate()
                try check()
                kind = try await onDisk(input, check: check) { [beginAccess, endAccess] checkpoint in
                    guard url.isFileURL, beginAccess(url) else { throw acquisitionFailure(.userRejected, input) }
                    defer { endAccess(url) }
                    return try LocalArtifactCapture.capture(url, in: writer, limit: limit, policy: archive, check: checkpoint)
                }
            case .remote(let url):
                let transfer = ArtifactHTTPTransfer(input: input, policy: policy, limit: limit, clock: clock, deadline: deadline,
                    protocolClasses: protocolClasses)
                var output: Int32 = -1
                defer { if output >= 0 { _ = close(output) } }
                try writer.file("input", executable: false) { descriptor in
                    output = dup(descriptor)
                    guard output >= 0 else { throw ArchiveStageIOError.storage }
                }
                let transferred = output
                output = -1
                try await transfer.receive(url, to: transferred)
                kind = captureKind.rawValue
            }
            let (digest, count, layout) = try await onDisk(input, check: check) { checkpoint in
                try writer.seal(checkpoint: checkpoint)
                return try withAcquisitionBytes(writer.url.appendingPathComponent("input"), limit: limit) { bytes in
                    var hash = SHA256()
                    for start in stride(from: 0, to: bytes.count, by: Int(archive.streamingBufferBytes)) {
                        try checkpoint()
                        hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing:
                            bytes[start..<min(start + Int(archive.streamingBufferBytes), bytes.count)]))
                    }
                    let digest = try SHA256Digest(bytes: Data(hash.finalize()))
                    let count = UInt64(bytes.count)
                    guard input.expectedDigest.map({ $0.digest == digest }) ?? true,
                          input.expectedByteCount.map({ $0 == count }) ?? true else {
                        throw acquisitionFailure(.integrityFailure, input)
                    }
                    let layout: AcquiredApplicationLayout?
                    switch captureKind {
                    case .application:
                        layout = try AcquiredApplicationLayout(bytes: bytes, policy: archive, check: checkpoint)
                    case .dependency:
                        layout = nil
                    case .catalogScreenshot:
                        do { _ = try CatalogDecodedImage(data: Data(bytes)) }
                        catch { throw acquisitionFailure(.invalidInput, input) }
                        try checkpoint()
                        layout = nil
                    }
                    return (digest, count, layout)
                }
            }
            try await revalidate()
            try check()
            let artifact = try ArtifactRef(id: ArtifactID(digest: .init(digest: digest), kind: ArtifactKindID(rawValue: kind)),
                byteCount: count, storageReferenceID: UUID())
            let stage = try ProtectedFileStage(id: artifact.storageReferenceID, source: .artifact(artifact),
                operation: input.operation, scope: input.scope, generations: input.generations,
                digest: digest, byteCount: count, deadline: deadline)
            sources.register(artifact, authorization: authorization, writer: writer)
            let staged: FileReceipt
            do {
                defer { sources.release(artifact) }
                staged = try await files.files(.stage(stage), authorization: authorization)
            }
            guard case .staged(let file) = staged.outcome else { throw failure(from: staged, input: input) }
            candidate = file
            try writer.discard()
            try await revalidate()
            try check()
            // If promotion is uncertain, M17 retains the original action and candidate ID.
            candidate = nil
            let promoted = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
            guard case .promoted(let file) = promoted.outcome else { throw failure(from: promoted, input: input) }
            candidate = file
            try await revalidate()
            let lease = try ArtifactLease(id: UUID(), artifact: artifact, operation: input.operation, scope: input.scope,
                generations: input.generations, deadline: deadline, issuedAt: clock.now())
            if let layout {
                let readLease = try await read(file, authorization: authorization)
                let application = try await archives.extract(readLease, for: lease, authorization: authorization,
                    policy: archive, linkBoundary: layout.root)
                do { try await archives.release(application, authorization: authorization) }
                catch {
                    // A quarantined extraction retains the exact original for owner recovery.
                    candidate = nil
                    throw error
                }
            }
            try await revalidate()
            try check()
            let request = try OriginalPayloadRequest(artifactID: artifact.id, byteCount: artifact.byteCount,
                operation: input.operation, scope: input.scope, generations: input.generations, deadline: deadline)
            publicationStarted = true
            let committed = try await repository.rememberOriginal(artifact, file: file, request: request,
                expected: expected, batchID: UUID())
            if committed != artifact { await removeCandidate(file, authorization: authorization) }
            try await revalidate()
            try check()
            return try ArtifactLease(id: lease.id, artifact: committed, operation: input.operation, scope: input.scope,
                generations: input.generations, deadline: deadline, issuedAt: clock.now())
        } catch {
            // The archive writer refuses to remove substituted objects. Partial store moves
            // and directory cleanup failures remain with their exact owner for reconciliation.
            try? writer.discard()
            let failure = normalized(error, input: input)
            if !publicationStarted, failure.effectCertainty != .unknown, failure.effectCertainty != .partial, let candidate {
                await removeCandidate(candidate, authorization: authorization)
            }
            throw failure
        }
    }

    private func onDisk<Value: Sendable>(
        _ input: AcquisitionSpec, check: @escaping @Sendable () throws -> Void,
        work: @escaping @Sendable (@escaping () throws -> Void) throws -> Value
    ) async throws -> Value {
        let cancellation = AcquisitionCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                diskLane.async {
                    let checkpoint = {
                        if cancellation.requested { throw acquisitionFailure(.cancelled, input) }
                        try check()
                    }
                    continuation.resume(with: Result {
                        try checkpoint()
                        return try work(checkpoint)
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private func read(_ file: ProtectedFileReference, authorization: FileScope) async throws -> ProtectedFileReadLease {
        let result = try await files.files(.read(file, leaseDeadline: authorization.deadline), authorization: authorization)
        switch result.outcome {
        case .readLease(let lease): return lease
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw ArchiveStageIOError.changedObject
        }
    }

    private func removeCandidate(_ file: ProtectedFileReference, authorization: FileScope) async {
        // Only exact, never-published files owned by this attempt are eligible.
        let command: ProtectedFileCommand = file.revision == 1
            ? .cleanupStage(file, expectedRevision: file.revision) : .remove(file, expectedRevision: file.revision)
        _ = try? await files.files(command, authorization: authorization)
    }

    private func failure(from receipt: FileReceipt, input: AcquisitionSpec) -> Failure {
        switch receipt.outcome {
        case .partial(let failure), .unknown(let failure): failure
        default: acquisitionFailure(.invariantViolation, input)
        }
    }

    private func normalized(_ error: Error, input: AcquisitionSpec) -> Failure {
        if let failure = error as? Failure { return failure }
        if error is CancellationError { return acquisitionFailure(.cancelled, input) }
        if let preflight = error as? ZIPPreflightError {
            return acquisitionFailure(preflight == .checksum ? .integrityFailure : .invalidInput, input)
        }
        if let io = error as? ArchiveStageIOError, io == .changedObject { return acquisitionFailure(.integrityFailure, input) }
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission {
            return acquisitionFailure(.userRejected, input)
        }
        if error is URLError { return acquisitionFailure(.transportFailure, input) }
        return acquisitionFailure(.persistenceFailure, input)
    }
}

private final class AcquisitionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var requested: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

private struct AcquiredApplicationLayout: Sendable {
    let root: BundleRelativePath

    init(bytes: UnsafeRawBufferPointer, policy: ArchivePolicy, check: @escaping () throws -> Void) throws {
        let members = try ZIPArchivePreflight(bytes: bytes, policy: policy, checkpoint: check).scan()
        var applications: Set<String> = []
        var propertyLists: Set<String> = []
        for member in members {
            try check()
            let parts = member.path.split(separator: "/")
            guard parts.count >= 2, parts[0] == "Payload", parts[1].hasSuffix(".app") else { continue }
            let application = "Payload/" + parts[1]
            applications.insert(application)
            if member.kind == .file, parts.count == 3, parts[2] == "Info.plist" { propertyLists.insert(application) }
        }
        guard applications.count == 1, let application = applications.first, propertyLists.contains(application) else {
            throw ZIPPreflightError.invalidPath
        }
        root = try BundleRelativePath(rawValue: application)
    }
}

func withAcquisitionBytes<T>(_ url: URL, limit: UInt64, use: (UnsafeRawBufferPointer) throws -> T) throws -> T {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw ArchiveStageIOError.changedObject }
    defer { _ = close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
          info.st_size > 0 else { throw ArchiveStageIOError.changedObject }
    guard UInt64(info.st_size) <= limit else { throw ZIPPreflightError.exceedsPolicy }
    let count = Int(info.st_size)
    guard let address = mmap(nil, count, PROT_READ, MAP_PRIVATE, descriptor, 0), address != MAP_FAILED else {
        throw ArchiveStageIOError.storage
    }
    defer { _ = munmap(address, count) }
    return try use(UnsafeRawBufferPointer(start: address, count: count))
}

func acquisitionFailure(_ code: FailureCode, _ input: AcquisitionSpec) -> Failure {
    let domain: FailureDomain
    switch code {
    case .cancelled, .deadlineExceeded: domain = .cancellation
    case .userRejected, .staleGeneration: domain = .authorization
    case .integrityFailure: domain = .security
    case .persistenceFailure: domain = .persistence
    case .transportFailure: domain = .transport
    default: domain = .artifact
    }
    return Failure(classification: .init(domain: domain, code: code, phase: .acquiring,
        retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}
