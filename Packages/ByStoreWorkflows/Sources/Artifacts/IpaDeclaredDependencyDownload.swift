import ByStoreDomain
import CryptoKit
import Foundation

/// A destination and optional expectations supplied by the M08 owner, independently of
/// the IPA's declaration. Permission to attach a file does not grant signing authority.
public struct IPADeclaredDependencyAdmission: Sendable {
    public let destination: BundleRelativePath
    public let expectedDigest: ArtifactContentDigest?
    public let expectedByteCount: UInt64?

    public init(destination: BundleRelativePath, expectedDigest: ArtifactContentDigest? = nil,
                expectedByteCount: UInt64? = nil) {
        self.destination = destination
        self.expectedDigest = expectedDigest
        self.expectedByteCount = expectedByteCount
    }
}

public struct IPADeclaredDependencyPlacement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let destination: BundleRelativePath
    public let lease: ArtifactLease

    fileprivate init(destination: BundleRelativePath, lease: ArtifactLease) {
        self.destination = destination
        self.lease = lease
    }

    public var description: String { "IPADeclaredDependencyPlacement(<redacted>)" }
    public var debugDescription: String { description }
}

/// The owner inserts the complete set into an isolated candidate stage and independently
/// reads back its exact destination bindings before the candidate can be handed onward.
public actor IpaDeclaredDependencyDownload {
    public typealias CurrentContext = IpaAndAppDirectoryAcquisition.CurrentContext
    public typealias Download = @Sendable (
        AcquisitionSpec, AcquisitionPolicy, @escaping @Sendable () async throws -> Void
    ) async throws -> ArtifactLease
    public typealias Apply = @Sendable (ArtifactLease, [IPADeclaredDependencyPlacement]) async throws -> ArtifactLease
    public typealias Readback = @Sendable (
        ArtifactLease, [BundleRelativePath]
    ) async throws -> [BundleRelativePath: ArtifactContentDigest]

    private struct Declaration: Decodable {
        let downloadURL: String
        let path: String?
    }

    private struct PropertyList: Decodable {
        let ALTDependencies: [Declaration]
    }

    private let clock: any MonotonicClock
    private let current: CurrentContext
    private let download: Download
    private let apply: Apply
    private let readback: Readback
    private let release: @Sendable (ArtifactLease) async -> Void
    private var running = false
    private var unresolved: ArtifactLease?

    public init(clock: any MonotonicClock, current: @escaping CurrentContext, download: @escaping Download,
                apply: @escaping Apply, readback: @escaping Readback, release: @escaping @Sendable (ArtifactLease) async -> Void) {
        self.clock = clock
        self.current = current
        self.download = download
        self.apply = apply
        self.readback = readback
        self.release = release
    }

    /// The caller obtains AltStore.plist from the confined app tree. A missing file
    /// leaves the original unchanged. Malformed declarations fail before downloads.
    public func prepare(
        _ propertyList: Data?, original: ArtifactLease, destinations: [IPADeclaredDependencyAdmission],
        policy: AcquisitionPolicy, archive: ArchivePolicy
    ) async throws -> ArtifactLease {
        if let unresolved { throw dependencyFailure(.unknownOutcome, unresolved) }
        guard !running else { throw dependencyFailure(.unavailable, original) }
        running = true
        defer { running = false }
        let current = current
        let clock = clock
        let check: @Sendable () async throws -> Void = {
            if Task.isCancelled { throw dependencyFailure(.cancelled, original) }
            let actual = try await current(original.operation)
            try original.validate(operation: original.operation, scope: actual.scope, generations: actual.generations, at: clock.now())
        }
        try await check()
        let plans = try requests(propertyList, original: original, destinations: destinations, policy: policy, archive: archive)
        if plans.isEmpty { return original }

        var placements: [IPADeclaredDependencyPlacement] = []
        var applyStarted = false
        var applied = false
        do {
            var total: UInt64 = 0
            for (path, request) in plans {
                try await check()
                let remaining = archive.totalExpandedBytes - total
                guard remaining > 0 else { throw dependencyFailure(.invalidInput, original) }
                let transfer = try AcquisitionPolicy(
                    maximumCompressedBytes: min(remaining, policy.maximumCompressedBytes, archive.singleEntryExpandedBytes),
                    maximumRedirects: policy.maximumRedirects, maximumElapsedNanoseconds: policy.maximumElapsedNanoseconds,
                    httpOriginConsent: policy.httpOriginConsent)
                try request.validate(policy: transfer, operation: original.operation, scope: original.scope,
                    generations: original.generations, at: clock.now())
                let lease = try await download(request, transfer, check)
                guard lease.operation == original.operation, lease.scope == original.scope,
                      lease.generations == original.generations else {
                    throw dependencyFailure(.staleGeneration, original)
                }
                placements.append(.init(destination: path, lease: lease))
                try lease.validate(operation: original.operation, scope: original.scope, generations: original.generations, at: clock.now())
                guard lease.deadline.instant <= original.deadline.instant,
                      lease.artifact.byteCount <= transfer.maximumCompressedBytes,
                      request.expectedDigest.map({ $0 == lease.artifact.id.digest }) ?? true,
                      request.expectedByteCount.map({ $0 == lease.artifact.byteCount }) ?? true else {
                    throw dependencyFailure(.integrityFailure, original)
                }
                total += lease.artifact.byteCount
            }

            try await check()
            applyStarted = true
            let candidate = try await apply(original, placements)
            applied = true
            try await check()
            try candidate.validate(operation: original.operation, scope: original.scope,
                                   generations: original.generations, at: clock.now())
            guard candidate.artifact.id != original.artifact.id,
                  candidate.deadline.instant <= original.deadline.instant else {
                throw dependencyFailure(.integrityFailure, original)
            }
            let expected = Dictionary(uniqueKeysWithValues: placements.map { ($0.destination, $0.lease.artifact.id.digest) })
            let observed = try await readback(candidate, placements.map(\.destination))
            try await check()
            guard observed == expected else { throw dependencyFailure(.integrityFailure, original) }
            for placement in placements { await release(placement.lease) }
            try await check()
            return candidate
        } catch {
            let failure = error as? Failure
            if applied || (applyStarted && failure?.effectCertainty != .unavailable)
                || failure?.effectCertainty == .unknown || failure?.effectCertainty == .partial {
                unresolved = original
                // Leave the original and the operation's resources bound for owner reconciliation.
                if let failure, failure.effectCertainty == .unknown || failure.effectCertainty == .partial { throw failure }
                throw dependencyFailure(.unknownOutcome, original)
            }
            for placement in placements { await release(placement.lease) }
            throw failure ?? dependencyFailure(error is CancellationError ? .cancelled : .persistenceFailure, original)
        }
    }

    private func requests(_ propertyList: Data?, original: ArtifactLease,
                          destinations: [IPADeclaredDependencyAdmission], policy: AcquisitionPolicy,
                          archive: ArchivePolicy) throws -> [(BundleRelativePath, AcquisitionSpec)] {
        guard let propertyList else { return [] }
        guard UInt64(propertyList.count) <= min(archive.singleEntryExpandedBytes, ArchivePolicy.maximumStreamingBufferBytes),
              UInt64(destinations.count) <= archive.entryCount,
              let decoded = try? PropertyListDecoder().decode(PropertyList.self, from: propertyList),
              decoded.ALTDependencies.count <= destinations.count else {
            throw dependencyFailure(.invalidInput, original)
        }
        var allowed: [String: IPADeclaredDependencyAdmission] = [:]
        for admission in destinations {
            let key = collisionKey(admission.destination)
            guard allowed.updateValue(admission, forKey: key) == nil else {
                throw dependencyFailure(.invalidInput, original)
            }
        }

        var result: [(BundleRelativePath, AcquisitionSpec)] = []
        for declaration in decoded.ALTDependencies {
            if Task.isCancelled { throw dependencyFailure(.cancelled, original) }
            guard !original.deadline.isExpired(at: clock.now()) else { throw dependencyFailure(.deadlineExceeded, original) }
            guard let url = URL(string: declaration.downloadURL),
                  declaration.path != nil || !url.lastPathComponent.contains("/"),
                  let path = try? BundleRelativePath(rawValue: declaration.path ?? url.lastPathComponent),
                  let admission = allowed.removeValue(forKey: collisionKey(path)),
                  admission.destination.rawValue.utf8.elementsEqual(path.rawValue.utf8) else {
                throw dependencyFailure(.invalidInput, original)
            }
            let identifiers = [original.artifact.id.digest.digest.hex, path.rawValue, url.absoluteString,
                               admission.expectedDigest?.digest.hex ?? "", admission.expectedByteCount.map(String.init) ?? ""]
            let fingerprint = try SHA256Digest(bytes: Data(SHA256.hash(data: JSONEncoder().encode(identifiers))))
            let request = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: fingerprint)),
                operation: original.operation, scope: original.scope, generations: original.generations, source: .remote(url),
                expectedDigest: admission.expectedDigest, expectedByteCount: admission.expectedByteCount, deadline: original.deadline)
            try request.validate(policy: policy, operation: original.operation, scope: original.scope,
                generations: original.generations, at: clock.now())
            result.append((path, request))
        }
        return result.sorted { $0.0.rawValue.utf8.lexicographicallyPrecedes($1.0.rawValue.utf8) }
    }

    private func collisionKey(_ path: BundleRelativePath) -> String {
        path.rawValue.precomposedStringWithCanonicalMapping.lowercased()
    }
}

private func dependencyFailure(_ code: FailureCode, _ input: ArtifactLease) -> Failure {
    let needsReconciliation = code == .unknownOutcome
    let cancelled = code == .cancelled
    return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .artifact,
        code: code, phase: .acquiring, retry: needsReconciliation ? .afterReconciliation : .never,
        effectCertainty: needsReconciliation ? .unknown : cancelled ? .cancelled : .unavailable,
        recoveryAction: needsReconciliation ? .reconcileEffect : .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}
