import ByStoreDomain
import Foundation
import ZIPFoundation

public struct ConfinedArchiveStage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let source: ProtectedFileReference
    public let operation: OperationIdentity
    public let expandedBytes: UInt64
    public let entryCount: Int
    public let deadline: MonotonicDeadline

    fileprivate init(id: UUID, source: ProtectedFileReference, operation: OperationIdentity, expandedBytes: UInt64, entryCount: Int,
                     deadline: MonotonicDeadline) {
        self.id = id
        self.source = source
        self.operation = operation
        self.expandedBytes = expandedBytes
        self.entryCount = entryCount
        self.deadline = deadline
    }

    public var description: String { "ConfinedArchiveStage(<redacted>)" }
    public var debugDescription: String { description }
}

/// One isolated ZIP pipeline for M08. Inputs come from an existing protected read lease and
/// the output remains an exclusive stage until an authorized owner consumes or releases it.
public actor ConfinedArchiveAdapter {
    private let files: ProtectedFileStore
    private let stageParent: URL
    private let clock: any MonotonicClock
    private let fault: (@Sendable (ArchiveStageFaultPoint, URL) -> Bool)?
    private var running = false
    private var stages: [UUID: (stage: ConfinedArchiveStage, writer: ArchiveStageWriter)] = [:]
    private var quarantined: [OperationIdentity: (source: ProtectedFileReference, writer: ArchiveStageWriter)] = [:]

    public init(files: ProtectedFileStore, stageParent: URL, clock: any MonotonicClock) {
        self.files = files
        self.stageParent = stageParent
        self.clock = clock
        self.fault = nil
    }

    @_spi(PrivateStore)
    public init(files: ProtectedFileStore, stageParent: URL, clock: any MonotonicClock,
                fault: @escaping @Sendable (ArchiveStageFaultPoint, URL) -> Bool) {
        self.files = files
        self.stageParent = stageParent
        self.clock = clock
        self.fault = fault
    }

    public func extract(_ lease: ProtectedFileReadLease, for artifact: ArtifactLease, authorization: FileScope, policy: ArchivePolicy,
                        linkBoundary: BundleRelativePath? = nil, executables: Set<BundleRelativePath> = [],
                        additionalFreeSpace: UInt64 = 0) async throws -> ConfinedArchiveStage {
        let source = lease.file
        try validate(authorization, for: source, action: .read)
        try artifact.validate(operation: artifact.operation, scope: source.scope, generations: source.generations, at: clock.now())
        guard artifact.artifact.storageReferenceID == source.id, artifact.artifact.id.digest.digest == source.digest,
              artifact.artifact.byteCount == source.byteCount else { throw archiveFailure(.staleGeneration, source: source) }
        let deadline = lease.deadline.instant <= artifact.deadline.instant ? lease.deadline : artifact.deadline
        try checkpoint(source, deadline: deadline, startedAt: clock.now(), policy: policy)
        guard !running, quarantined[artifact.operation] == nil,
              !stages.values.contains(where: { $0.stage.operation == artifact.operation }) else {
            throw archiveFailure(.unavailable, source: source)
        }
        guard (1...policy.compressedInputBytes).contains(source.byteCount),
              UInt64(executables.count) <= policy.entryCount else { throw archiveFailure(.invalidInput, source: source) }
        running = true
        defer { running = false }
        let capture = ArchiveStageCapture()
        let id = UUID()
        let startedAt = clock.now()
        let clock = self.clock
        let stageParent = self.stageParent
        let fault = self.fault
        let check: @Sendable () throws -> Void = {
            try checkArchiveClock(clock, source: source, deadline: deadline, startedAt: startedAt, policy: policy)
        }
        do {
            try await files.withBorrowedFile(lease, authorization: authorization) { bytes in
                do {
                    try check()
                    guard UInt64(bytes.count) == source.byteCount else { throw ZIPPreflightError.malformed }
                    let members = try ZIPArchivePreflight(bytes: bytes, policy: policy, checkpoint: check).scan()
                    try verifyEngineMembers(bytes: bytes, expected: members, checkpoint: check)
                    var links: [String: String] = [:]
                    var expanded: UInt64 = 0
                    for member in members {
                        try check()
                        expanded += UInt64(member.expanded)
                        if member.kind == .link {
                            var link = Data()
                            try streamZIPMember(member, bytes: bytes, policy: policy, checkpoint: check) { link.append($0) }
                            guard let target = String(data: link, encoding: .utf8) else { throw ZIPPreflightError.invalidPath }
                            links[member.path] = target
                        }
                    }
                    let tree = try CheckedArchiveTree(members: members, links: links, boundary: linkBoundary?.rawValue,
                                                      policy: policy, checkpoint: check)
                    let requestedExecutables = Set(executables.map(\.rawValue))
                    let regular = Set(members.lazy.filter { $0.kind == .file }.map(\.path))
                    guard requestedExecutables.isSubset(of: regular) else { throw ZIPPreflightError.invalidPath }
                    let (requiredBytes, overflow) = expanded.addingReportingOverflow(additionalFreeSpace)
                    guard !overflow else { throw ZIPPreflightError.exceedsPolicy }
                    try check()
                    let writer = try ArchiveStageWriter(parentURL: stageParent, id: id, requiredBytes: requiredBytes, fault: fault)
                    capture.set(writer)
                    try writer.protect()
                    for path in tree.directories {
                        try check()
                        try writer.directory(path)
                    }
                    for member in members where member.kind == .file {
                        try check()
                        try writer.file(member.path, executable: requestedExecutables.contains(member.path)) { descriptor in
                            try streamZIPMember(member, bytes: bytes, policy: policy, checkpoint: check) {
                                try ArchiveStageWriter.writeAll($0, to: descriptor, checkpoint: check)
                            }
                        }
                    }
                    for member in members where member.kind == .link {
                        try check()
                        guard let target = tree.links[member.path] else { throw ZIPPreflightError.invalidPath }
                        try writer.link(member.path, target: target)
                    }
                    try writer.seal(checkpoint: check)
                    try check()
                    capture.finish(.init(id: id, source: source, operation: artifact.operation, expandedBytes: expanded,
                                         entryCount: members.count, deadline: deadline))
                } catch {
                    throw normalizeArchiveError(error, source: source)
                }
            }
            try check()
            guard let stage = capture.stage, let writer = capture.writer else {
                throw archiveFailure(.integrityFailure, source: source)
            }
            stages[id] = (stage, writer)
            return stage
        } catch {
            if let writer = capture.writer {
                do { try writer.discard() }
                catch { quarantined[artifact.operation] = (source, writer) }
            }
            throw normalizeArchiveError(error, source: source)
        }
    }

    public func withStage<Result: Sendable>(_ stage: ConfinedArchiveStage, authorization: FileScope,
                                           use: @Sendable (URL) throws -> Result) throws -> Result {
        try validate(authorization, for: stage.source, action: .read, operation: stage.operation)
        guard !stage.deadline.isExpired(at: clock.now()), let registered = stages[stage.id],
              registered.stage == stage else { throw archiveFailure(.staleGeneration, source: stage.source) }
        if Task.isCancelled { throw archiveFailure(.cancelled, source: stage.source) }
        do { try registered.writer.verifyRoot() }
        catch { throw archiveFailure(.integrityFailure, source: stage.source) }
        return try use(registered.writer.url)
    }

    public func release(_ stage: ConfinedArchiveStage, authorization: FileScope) throws {
        try validate(authorization, for: stage.source, action: .delete, operation: stage.operation)
        guard let registered = stages[stage.id], registered.stage == stage else {
            throw archiveFailure(.staleGeneration, source: stage.source)
        }
        do { try registered.writer.discard() }
        catch {
            quarantined[stage.operation] = (stage.source, registered.writer)
            stages.removeValue(forKey: stage.id)
            throw archiveFailure(.persistenceFailure, source: stage.source)
        }
        stages.removeValue(forKey: stage.id)
    }

    public func recoverQuarantine(authorization: FileScope) throws -> Bool {
        guard let retained = quarantined[authorization.operation] else { return false }
        try validate(authorization, for: retained.source, action: .delete, operation: authorization.operation)
        do { try retained.writer.discard() }
        catch { throw archiveFailure(.persistenceFailure, source: retained.source) }
        quarantined.removeValue(forKey: authorization.operation)
        return true
    }

    private func validate(_ authorization: FileScope, for source: ProtectedFileReference, action: FileAction,
                          operation: OperationIdentity? = nil) throws {
        guard authorization.rootID == source.rootID else { throw archiveFailure(.staleGeneration, source: source) }
        try authorization.validate(action: action, owner: source.owner, operation: operation ?? source.operation, scope: source.scope,
                                   generations: source.generations, at: clock.now())
    }

    private func checkpoint(_ source: ProtectedFileReference, deadline: MonotonicDeadline,
                            startedAt: MonotonicInstant, policy: ArchivePolicy) throws {
        try checkArchiveClock(clock, source: source, deadline: deadline, startedAt: startedAt, policy: policy)
    }
}

private final class ArchiveStageCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var ownedWriter: ArchiveStageWriter?
    private var ownedStage: ConfinedArchiveStage?

    var writer: ArchiveStageWriter? { lock.withLock { ownedWriter } }
    var stage: ConfinedArchiveStage? { lock.withLock { ownedStage } }
    func set(_ writer: ArchiveStageWriter) { lock.withLock { ownedWriter = writer } }
    func finish(_ stage: ConfinedArchiveStage) { lock.withLock { ownedStage = stage } }
}

private func verifyEngineMembers(bytes: UnsafeRawBufferPointer, expected: [CheckedZIPMember],
                                 checkpoint: () throws -> Void) throws {
    guard !expected.isEmpty else { return }
    guard let address = bytes.baseAddress else { throw ZIPPreflightError.malformed }
    let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: address), count: bytes.count, deallocator: .none)
    let archive = try Archive(data: data, accessMode: .read)
    let iterator = archive.makeIterator()
    for member in expected {
        try checkpoint()
        guard let entry = iterator.next(), entry.path == member.path || entry.path == member.path + "/",
              entry.compressedSize == member.compressed.count, entry.uncompressedSize == member.expanded,
              entry.checksum == member.crc else { throw ZIPPreflightError.malformed }
    }
    guard iterator.next() == nil else { throw ZIPPreflightError.malformed }
}

private func streamZIPMember(_ member: CheckedZIPMember, bytes: UnsafeRawBufferPointer, policy: ArchivePolicy,
                             checkpoint: () throws -> Void, consume: (Data) throws -> Void) throws {
    var produced = 0
    let buffer = Int(policy.streamingBufferBytes)
    func checkedOutput(_ data: Data) throws {
        try checkpoint()
        guard data.count <= buffer, data.count <= member.expanded - produced else { throw ZIPPreflightError.exceedsPolicy }
        produced += data.count
        if !data.isEmpty { try consume(data) }
    }
    let crc: UInt32
    if member.method == 0 {
        var checksum: UInt32 = 0
        for offset in stride(from: member.compressed.lowerBound, to: member.compressed.upperBound, by: buffer) {
            try checkpoint()
            let end = min(offset + buffer, member.compressed.upperBound)
            let chunk = Data(bytes[offset..<end])
            try checkedOutput(chunk)
            checksum = chunk.crc32(checksum: checksum)
        }
        crc = checksum
    } else {
        var supplied = 0
        var flushed = false
        var emptyAt: Int?
        do {
            crc = try Data.decompress(size: Int64(member.compressed.count), bufferSize: buffer, skipCRC32: false,
                provider: { offset, count in
                    try checkpoint()
                    guard offset == supplied, count >= 0, count <= member.compressed.count - supplied else {
                        throw ZIPPreflightError.malformed
                    }
                    if count == 0 {
                        guard !flushed, supplied == member.compressed.count else { throw ZIPPreflightError.malformed }
                        flushed = true
                    }
                    let start = member.compressed.lowerBound + supplied
                    supplied += count
                    return Data(bytes[start..<(start + count)])
                }, consumer: { data in
                    if data.isEmpty {
                        guard emptyAt != supplied else { throw ZIPPreflightError.malformed }
                        emptyAt = supplied
                    } else {
                        emptyAt = nil
                    }
                    try checkedOutput(data)
                })
        } catch {
            // ZIPFoundation keeps its codec errors internal. Preserve errors from our
            // provider and consumer, and classify a decoder failure as invalid archive data.
            if error is Failure || error is CancellationError || error is ZIPPreflightError || error is ArchiveStageIOError {
                throw error
            }
            throw ZIPPreflightError.malformed
        }
        guard supplied == member.compressed.count else { throw ZIPPreflightError.malformed }
    }
    guard produced == member.expanded, crc == member.crc else { throw ZIPPreflightError.checksum }
}

private func checkArchiveClock(_ clock: any MonotonicClock, source: ProtectedFileReference, deadline: MonotonicDeadline,
                               startedAt: MonotonicInstant, policy: ArchivePolicy) throws {
    if Task.isCancelled { throw archiveFailure(.cancelled, source: source) }
    let now = clock.now()
    guard !deadline.isExpired(at: now), now >= startedAt,
          now.uptimeNanoseconds - startedAt.uptimeNanoseconds < policy.processingNanoseconds else {
        throw archiveFailure(.deadlineExceeded, source: source)
    }
}

private func normalizeArchiveError(_ error: Error, source: ProtectedFileReference) -> Failure {
    if let failure = error as? Failure { return failure }
    if error is CancellationError { return archiveFailure(.cancelled, source: source) }
    if error is ArchiveStageIOError { return archiveFailure(.persistenceFailure, source: source) }
    if let input = error as? ZIPPreflightError {
        switch input {
        case .invalidPath, .exceedsPolicy: return archiveFailure(.invalidInput, source: source)
        case .malformed, .checksum: return archiveFailure(.integrityFailure, source: source)
        }
    }
    if error is Archive.ArchiveError { return archiveFailure(.integrityFailure, source: source) }
    return archiveFailure(.persistenceFailure, source: source)
}

private func archiveFailure(_ code: FailureCode, source: ProtectedFileReference) -> Failure {
    Failure(classification: .init(domain: .artifact, code: code, phase: .acquiring, retry: .never,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: source.operation.operationID, attemptID: source.operation.attemptID, scope: source.scope)
}
