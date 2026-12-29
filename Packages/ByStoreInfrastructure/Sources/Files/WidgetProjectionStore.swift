import ByStoreDomain
import CryptoKit
import Darwin
import Foundation
import ImageIO

/// M17's P20 writer. The M01 composition provides canonical, allowlisted WidgetShared bytes.
/// This store has no decoder for private models or for the independent widget wire schema.
public actor WidgetProjectionStore {
    private static let maximumSnapshotBytes = 512 * 1_024
    private static let maximumIconBytes = 8 * 1_024 * 1_024
    // More than two uncompressed 180×180 RGBA images per supported app, with room for
    // metadata and ordinary encoding overhead. Applies to a complete publication.
    private static let maximumGenerationBytes = 64 * 1_024 * 1_024
    private static let current = "current"
    private static let staging = ".staging"
    private static let snapshotName = "snapshot.json"
    private static let revisionName = "revision"

    @_spi(WidgetProjectionTesting) public enum FaultPoint: Equatable, Sendable { case snapshot, readback, cleanup }

    private let root: URL
    private let clock: any MonotonicClock
    private let fault: (@Sendable (FaultPoint) -> Bool)?

    public init(root: URL, clock: any MonotonicClock) {
        self.root = root
        self.clock = clock
        self.fault = nil
    }

    @_spi(WidgetProjectionTesting) public init(root: URL, clock: any MonotonicClock,
                                               fault: @escaping @Sendable (FaultPoint) -> Bool) {
        self.root = root
        self.clock = clock
        self.fault = fault
    }

    /// The scope is checked by M16 against its committed owner immediately before the swap.
    /// The expected revision applies to this shared generation, independently of private scope revisions.
    public func commit(revision: ProjectionRevision, expectedRevision: UInt64, snapshot: Data,
                       icons: [WidgetIconReference: Data], deadline: MonotonicDeadline,
                       revalidate: @Sendable () async throws -> Void) async throws -> ProjectionRevision {
        try check(deadline)
        let (next, overflow) = expectedRevision.addingReportingOverflow(1)
        guard !overflow, revision.rawValue == next else { throw failure(.staleGeneration) }
        guard !snapshot.isEmpty, snapshot.count <= Self.maximumSnapshotBytes,
              icons.count <= WidgetProjection.maximumApplications else { throw failure(.invalidInput) }
        var entries = [Self.snapshotName: snapshot, Self.revisionName: Data(String(next).utf8)]
        var remaining = Self.maximumGenerationBytes - snapshot.count
        for (reference, bytes) in icons {
            try check(deadline)
            let name = reference.digest.hex + ".png"
            guard entries[name] == nil, !bytes.isEmpty, bytes.count <= Self.maximumIconBytes, bytes.count <= remaining,
                  Data(SHA256.hash(data: bytes)) == reference.digest.bytes,
                  Self.matchesPNG(bytes, reference) else { throw failure(.invalidInput) }
            entries[name] = bytes
            remaining -= bytes.count
        }

        let directory = try openRoot()
        defer { _ = Darwin.close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw failure(.unavailable, phase: .acquiring) }

        let live = try openGeneration(Self.current, in: directory)
        defer { if let live { _ = Darwin.close(live) } }
        let observed = try live.map(readRevision) ?? 0
        if let live, observed == next {
            try await revalidate()
            try check(deadline)
            try matches(live, expected: entries)
            try check(deadline)
            try retireStaging(in: directory, alreadyCommitted: true)
            return revision
        }
        guard observed == expectedRevision else { throw failure(.staleGeneration) }
        try retireStaging(in: directory, alreadyCommitted: false)

        guard mkdirat(directory, Self.staging, 0o700) == 0,
              let staging = try openGeneration(Self.staging, in: directory) else { throw failure(.persistenceFailure) }
        defer { _ = Darwin.close(staging) }

        do {
            // Install the icons and revision before writing the JSON, all under the hidden generation.
            for name in entries.keys.sorted() where name != Self.snapshotName {
                try check(deadline)
                if let data = entries[name] { try write(data, named: name, in: staging) }
            }
            if fault?(.snapshot) == true { throw failure(.persistenceFailure) }
            try write(snapshot, named: Self.snapshotName, in: staging)
            try await revalidate()
            try check(deadline)
            try matches(staging, expected: entries)
            var held = stat(), named = stat()
            guard fstat(staging, &held) == 0, fstatat(directory, Self.staging, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino else { throw failure(.integrityFailure) }
            guard fsync(staging) == 0 else { throw failure(.persistenceFailure) }
            try check(deadline)
            let flags = UInt32(live == nil ? RENAME_EXCL : RENAME_SWAP)
            guard renameatx_np(directory, Self.staging, directory, Self.current, flags) == 0 else {
                throw failure(.persistenceFailure)
            }
        } catch {
            // An interrupted staging directory remains bounded and owned by this writer.
            // A cleanup error must not replace the primary failure or damage the live generation.
            try? retireStaging(in: directory, alreadyCommitted: false)
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .persistenceFailure,
                phase: .committing, retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt))
        }

        do {
            guard fsync(directory) == 0, fault?(.readback) != true,
                  let committed = try openGeneration(Self.current, in: directory) else {
                throw failure(.unknownOutcome, certainty: .unknown)
            }
            defer { _ = Darwin.close(committed) }
            try matches(committed, expected: entries)
        } catch {
            throw failure(.unknownOutcome, certainty: .unknown)
        }
        try retireStaging(in: directory, alreadyCommitted: true)
        return revision
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, phase: .validating, certainty: .cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, phase: .validating) }
    }

    private func openRoot() throws -> Int32 {
        let path = root.path
        let components = path.split(separator: "/")
        guard root.isFileURL, path.hasPrefix("/"), !path.contains("\0"), !components.isEmpty,
              components.allSatisfy({ $0 != "." && $0 != ".." }) else { throw failure(.invalidInput) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = Darwin.open("/", flags)
        guard fd >= 0 else { throw failure(.unavailable, phase: .acquiring) }
        for component in components {
            let child = openat(fd, String(component), flags)
            _ = Darwin.close(fd)
            guard child >= 0 else { throw failure(.unavailable, phase: .acquiring) }
            fd = child
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o002 == 0 else {
            _ = Darwin.close(fd)
            throw failure(.unavailable, phase: .acquiring)
        }
        return fd
    }

    private func openGeneration(_ name: String, in directory: Int32) throws -> Int32? {
        let fd = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw failure(.integrityFailure)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            _ = Darwin.close(fd)
            throw failure(.integrityFailure)
        }
        return fd
    }

    private func readRevision(_ directory: Int32) throws -> UInt64 {
        let bytes = try read(Self.revisionName, in: directory, limit: 20)
        guard let raw = String(data: bytes, encoding: .utf8), let revision = UInt64(raw), revision > 0,
              String(revision) == raw else { throw failure(.integrityFailure) }
        return revision
    }

    private func matches(_ directory: Int32, expected: [String: Data]) throws {
        guard Set(try fileNames(in: directory)) == Set(expected.keys) else { throw failure(.integrityFailure) }
        for (name, data) in expected {
            guard try read(name, in: directory, limit: data.count) == data else { throw failure(.integrityFailure) }
        }
    }

    private func write(_ data: Data, named name: String, in directory: Int32) throws {
        let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw failure(.persistenceFailure) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
            try file.close()
        } catch {
            throw failure(.persistenceFailure)
        }
    }

    private func read(_ name: String, in directory: Int32, limit: Int) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw failure(.integrityFailure) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= limit,
              let bytes = try? file.read(upToCount: limit + 1), bytes.count == info.st_size else {
            throw failure(.integrityFailure)
        }
        return bytes
    }

    private func fileNames(in directory: Int32) throws -> [String] {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure(.persistenceFailure) }
        guard let stream = fdopendir(fd) else {
            _ = Darwin.close(fd)
            throw failure(.persistenceFailure)
        }
        defer { _ = closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw failure(.persistenceFailure) }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            let suffix = name.hasSuffix(".png") ? name.dropLast(4) : ""
            let allowedIcon = suffix.utf8.count == 64
                && suffix.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            guard names.count < WidgetProjection.maximumApplications + 2,
                  allowedIcon || name == Self.snapshotName || name == Self.revisionName else {
                throw failure(.integrityFailure)
            }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else {
                throw failure(.integrityFailure)
            }
            names.append(name)
        }
    }

    private func retireStaging(in directory: Int32, alreadyCommitted: Bool) throws {
        do {
            guard let retired = try openGeneration(Self.staging, in: directory) else { return }
            defer { _ = Darwin.close(retired) }
            if alreadyCommitted, fault?(.cleanup) == true { throw failure(.persistenceFailure) }
            for name in try fileNames(in: retired) {
                guard unlinkat(retired, name, 0) == 0 else { throw failure(.persistenceFailure) }
            }
            guard unlinkat(directory, Self.staging, AT_REMOVEDIR) == 0, fsync(directory) == 0 else {
                throw failure(.persistenceFailure)
            }
        } catch {
            throw failure(alreadyCommitted ? .partialEffect : .persistenceFailure,
                          phase: .cleaning, certainty: alreadyCommitted ? .partial : .unavailable)
        }
    }

    private static func matchesPNG(_ bytes: Data, _ reference: WidgetIconReference) -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return false }
        return (properties[kCGImagePropertyPixelWidth as String] as? Int) == Int(reference.pixelWidth)
            && (properties[kCGImagePropertyPixelHeight as String] as? Int) == Int(reference.pixelHeight)
            && CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }

    private func failure(_ code: FailureCode, phase: FailurePhase = .committing,
                         certainty: EffectCertainty = .unavailable) -> Failure {
        let reconcile = certainty == .unknown || certainty == .partial
        return Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
            code: code, phase: phase, retry: reconcile ? .afterReconciliation : .newAttempt,
            effectCertainty: certainty, recoveryAction: reconcile ? .reconcileEffect : .startNewAttempt))
    }
}
