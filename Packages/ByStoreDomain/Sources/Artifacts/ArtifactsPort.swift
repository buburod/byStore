import Foundation

enum ArtifactContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .artifact,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }
}

private func artifactTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func artifactBundleIdentifierIsValid(_ value: String) -> Bool {
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    guard artifactTextIsValid(value, maximumUTF8Count: 255), components.count >= 2 else { return false }
    return components.allSatisfy { component in
        !component.isEmpty && component.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95
        }
    }
}

private func sameOperation(_ lhs: OperationIdentity, _ rhs: OperationIdentity) -> Bool {
    lhs.operationID == rhs.operationID && lhs.attemptID == rhs.attemptID
}

/// The public input is an opaque selection token; URL/path access and security-scoped resource
/// handles stay in the app adapter and never cross this Domain boundary.
public enum AcquisitionSource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case localSelection(UUID)
    case remote(URL)

    public var description: String { "AcquisitionSource(<redacted>)" }
    public var debugDescription: String { description }
}

/// Explicit, per-origin consent for the accepted HTTP/local-network compatibility exception.
/// It is scoped to one operation context and does not turn downloaded bytes into trusted code.
public struct HTTPOriginConsent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let origin: String
    public let scope: Scope
    public let generations: ContextGenerations
    public let consentedAt: Date

    public init(
        id: UUID,
        origin: URL,
        scope: Scope,
        generations: ContextGenerations,
        consentedAt: Date
    ) throws {
        guard let canonicalOrigin = Self.canonicalOrigin(origin),
              URLComponents(url: origin, resolvingAgainstBaseURL: false)?.scheme?.lowercased() == "http" else {
            throw ArtifactContractFailure.invalid(scope: scope)
        }
        self.id = id
        self.origin = canonicalOrigin
        self.scope = scope
        self.generations = generations
        self.consentedAt = consentedAt
    }

    fileprivate static func canonicalOrigin(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else {
            return nil
        }
        let port = components.port
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return "\(scheme)://\(host)" + (port.map { defaultPort ? "" : ":\($0)" } ?? "")
    }

    public var description: String { "HTTPOriginConsent(<redacted>)" }
    public var debugDescription: String { description }
}

/// ENT-17 request identity plus frozen user/feed selection. No path, file bytes, credentials or
/// URL diagnostics cross this Domain value. Call validate against the live owner context.
public struct AcquisitionSpec: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let download: DownloadIdentity
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let source: AcquisitionSource
    public let expectedDigest: ArtifactContentDigest?
    public let expectedByteCount: UInt64?
    public let releaseID: ReleaseID?
    public let deadline: MonotonicDeadline

    public init(
        download: DownloadIdentity,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        source: AcquisitionSource,
        expectedDigest: ArtifactContentDigest? = nil,
        expectedByteCount: UInt64? = nil,
        releaseID: ReleaseID? = nil,
        deadline: MonotonicDeadline
    ) throws {
        guard expectedByteCount.map({ $0 > 0 && $0 <= ArchivePolicy.maximumCompressedInputBytes }) ?? true else {
            throw ArtifactContractFailure.invalid(operation: operation, scope: scope)
        }
        if case .remote(let url) = source {
            guard HTTPOriginConsent.canonicalOrigin(url) != nil,
                  let scheme = URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else {
                throw ArtifactContractFailure.invalid(operation: operation, scope: scope)
            }
        }
        self.download = download
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.source = source
        self.expectedDigest = expectedDigest
        self.expectedByteCount = expectedByteCount
        self.releaseID = releaseID
        self.deadline = deadline
    }

    public func validate(
        policy: AcquisitionPolicy,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw ArtifactContractFailure.cancelled(operation: operation, scope: scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired(operation: operation, scope: scope)
        }
        guard operation == expectedOperation,
              scope == expectedScope,
              generations == expectedGenerations else {
            throw ArtifactContractFailure.stale(operation: expectedOperation, scope: expectedScope)
        }
        if let expectedByteCount, expectedByteCount > policy.maximumCompressedBytes {
            throw ArtifactContractFailure.invalid(operation: operation, scope: scope)
        }
        if case .remote(let url) = source {
            guard let scheme = URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme?.lowercased(),
                  let origin = HTTPOriginConsent.canonicalOrigin(url) else {
                throw ArtifactContractFailure.invalid(operation: operation, scope: scope)
            }
            if scheme == "http" {
                guard let consent = policy.httpOriginConsent,
                      consent.origin == origin,
                      consent.scope == scope,
                      consent.generations == generations else {
                    throw ArtifactContractFailure.make(
                        .userRejected,
                        domain: .authorization,
                        operation: operation,
                        scope: scope
                    )
                }
            }
        }
    }

    public var description: String { "AcquisitionSpec(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded acquisition policy. It can tighten accepted limits, but cannot raise hard ceilings or
/// disable redirect, content-integrity or deadline checks.
public struct AcquisitionPolicy: Hashable, Sendable {
    static let maximumSupportedRedirects = 5

    public let maximumCompressedBytes: UInt64
    public let maximumRedirects: UInt8
    public let maximumElapsedNanoseconds: UInt64
    public let httpOriginConsent: HTTPOriginConsent?

    public init(
        maximumCompressedBytes: UInt64 = ArchivePolicy.maximumCompressedInputBytes,
        maximumRedirects: UInt8 = 5,
        maximumElapsedNanoseconds: UInt64 = 1_200_000_000_000,
        httpOriginConsent: HTTPOriginConsent? = nil
    ) throws {
        guard (1...ArchivePolicy.maximumCompressedInputBytes).contains(maximumCompressedBytes),
              maximumRedirects <= Self.maximumSupportedRedirects,
              (1...1_200_000_000_000).contains(maximumElapsedNanoseconds) else {
            throw ArtifactContractFailure.invalid()
        }
        self.maximumCompressedBytes = maximumCompressedBytes
        self.maximumRedirects = maximumRedirects
        self.maximumElapsedNanoseconds = maximumElapsedNanoseconds
        self.httpOriginConsent = httpOriginConsent
    }
}

/// Immutable reference to complete bytes in the private artifact store. The storage reference is
/// opaque and is not a path or authority by itself.
public struct ArtifactRef: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: ArtifactID
    public let byteCount: UInt64
    public let manifestID: ManifestID?
    public let storageReferenceID: UUID

    public init(
        id: ArtifactID,
        byteCount: UInt64,
        manifestID: ManifestID? = nil,
        storageReferenceID: UUID
    ) throws {
        guard byteCount > 0,
              artifactTextIsValid(id.kind.rawValue, maximumUTF8Count: 64),
              id.kind.rawValue.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 95
              }) else {
            throw ArtifactContractFailure.invalid()
        }
        self.id = id
        self.byteCount = byteCount
        self.manifestID = manifestID
        self.storageReferenceID = storageReferenceID
    }

    public var description: String { "ArtifactRef(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded active read claim on immutable bytes. Owners explicitly release leases; the storage
/// adapter retains ownership of the opaque reference.
public struct ArtifactLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let artifact: ArtifactRef
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        artifact: ArtifactRef,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired(operation: operation, scope: scope)
        }
        self.id = id
        self.artifact = artifact
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    public func validate(
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw ArtifactContractFailure.cancelled(operation: operation, scope: scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired(operation: operation, scope: scope)
        }
        guard operation == expectedOperation, scope == expectedScope, generations == expectedGenerations else {
            throw ArtifactContractFailure.stale(operation: expectedOperation, scope: expectedScope)
        }
    }

    public var description: String { "ArtifactLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Hard ceilings accepted for archive processing. Policies may lower but never raise these
/// limits; integrity and no-follow path checks have no disabling switches.
public struct ArchivePolicy: Hashable, Sendable {
    public static let maximumCompressedInputBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    public static let maximumEntryExpandedBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    public static let maximumExpandedBytes: UInt64 = 32 * 1_024 * 1_024 * 1_024
    public static let maximumEntries: UInt64 = 500_000
    public static let maximumPathUTF8Bytes: UInt64 = 4_096
    public static let maximumPathDepth: UInt64 = 64
    public static let maximumExpansionRatio: UInt64 = 1_000
    public static let maximumProcessingNanoseconds: UInt64 = 1_200_000_000_000
    public static let maximumStreamingBufferBytes: UInt64 = 8 * 1_024 * 1_024

    public let compressedInputBytes: UInt64
    public let singleEntryExpandedBytes: UInt64
    public let totalExpandedBytes: UInt64
    public let entryCount: UInt64
    public let pathUTF8Bytes: UInt64
    public let pathDepth: UInt64
    public let expansionRatio: UInt64
    public let processingNanoseconds: UInt64
    public let streamingBufferBytes: UInt64

    public init(
        compressedInputBytes: UInt64 = Self.maximumCompressedInputBytes,
        singleEntryExpandedBytes: UInt64 = Self.maximumEntryExpandedBytes,
        totalExpandedBytes: UInt64 = Self.maximumExpandedBytes,
        entryCount: UInt64 = Self.maximumEntries,
        pathUTF8Bytes: UInt64 = Self.maximumPathUTF8Bytes,
        pathDepth: UInt64 = Self.maximumPathDepth,
        expansionRatio: UInt64 = Self.maximumExpansionRatio,
        processingNanoseconds: UInt64 = Self.maximumProcessingNanoseconds,
        streamingBufferBytes: UInt64 = Self.maximumStreamingBufferBytes
    ) throws {
        guard (1...Self.maximumCompressedInputBytes).contains(compressedInputBytes),
              (1...Self.maximumEntryExpandedBytes).contains(singleEntryExpandedBytes),
              (1...Self.maximumExpandedBytes).contains(totalExpandedBytes),
              singleEntryExpandedBytes <= totalExpandedBytes,
              (1...Self.maximumEntries).contains(entryCount),
              (1...Self.maximumPathUTF8Bytes).contains(pathUTF8Bytes),
              (1...Self.maximumPathDepth).contains(pathDepth),
              (1...Self.maximumExpansionRatio).contains(expansionRatio),
              (1...Self.maximumProcessingNanoseconds).contains(processingNanoseconds),
              (1...Self.maximumStreamingBufferBytes).contains(streamingBufferBytes) else {
            throw ArtifactContractFailure.invalid()
        }
        self.compressedInputBytes = compressedInputBytes
        self.singleEntryExpandedBytes = singleEntryExpandedBytes
        self.totalExpandedBytes = totalExpandedBytes
        self.entryCount = entryCount
        self.pathUTF8Bytes = pathUTF8Bytes
        self.pathDepth = pathDepth
        self.expansionRatio = expansionRatio
        self.processingNanoseconds = processingNanoseconds
        self.streamingBufferBytes = streamingBufferBytes
    }
}

public enum ArtifactTargetKind: String, CaseIterable, Hashable, Sendable {
    case mainApplication
    case appExtension
    case nestedCode
}

/// Digest metadata for one file in an inspected immutable bundle.
public struct ManifestResource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: BundleRelativePath
    public let digest: SHA256Digest
    public let byteCount: UInt64

    public init(path: BundleRelativePath, digest: SHA256Digest, byteCount: UInt64) throws {
        guard byteCount > 0 else { throw ArtifactContractFailure.invalid() }
        self.path = path
        self.digest = digest
        self.byteCount = byteCount
    }

    public var description: String { "ManifestResource(<redacted>)" }
    public var debugDescription: String { description }
}

/// One app, extension or nested-code node in the canonical ENT-12 target graph.
public struct ManifestTarget: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumResources = 4_096

    public let path: BundleRelativePath
    public let kind: ArtifactTargetKind
    public let parentPath: BundleRelativePath?
    public let originalBundleID: OriginalBundleID?
    public let executablePath: BundleRelativePath
    public let executableDigest: SHA256Digest
    public let infoPlistDigest: SHA256Digest
    public let entitlementsDigest: SHA256Digest?
    public let resources: [ManifestResource]
    public let byteCount: UInt64

    public init(
        path: BundleRelativePath,
        kind: ArtifactTargetKind,
        parentPath: BundleRelativePath? = nil,
        originalBundleID: OriginalBundleID? = nil,
        executablePath: BundleRelativePath,
        executableDigest: SHA256Digest,
        infoPlistDigest: SHA256Digest,
        entitlementsDigest: SHA256Digest? = nil,
        resources: [ManifestResource] = [],
        byteCount: UInt64
    ) throws {
        guard byteCount > 0,
              resources.count <= Self.maximumResources,
              Set(resources.map(\.path)).count == resources.count,
              resources.allSatisfy({ $0.path.rawValue.hasPrefix(path.rawValue + "/") }),
              !resources.contains(where: { $0.path == executablePath }),
              executablePath.rawValue.hasPrefix(path.rawValue + "/"),
              executablePath != path else {
            throw ArtifactContractFailure.invalid()
        }
        switch kind {
        case .mainApplication:
            guard parentPath == nil,
                  let originalBundleID,
                  artifactBundleIdentifierIsValid(originalBundleID.rawValue),
                  path.rawValue.hasSuffix(".app") else {
                throw ArtifactContractFailure.invalid()
            }
        case .appExtension:
            guard let parentPath,
                  originalBundleID.map({ artifactBundleIdentifierIsValid($0.rawValue) }) == true,
                  path.rawValue.hasSuffix(".appex"),
                  path.rawValue.hasPrefix(parentPath.rawValue + "/PlugIns/") else {
                throw ArtifactContractFailure.invalid()
            }
        case .nestedCode:
            guard originalBundleID.map({ artifactBundleIdentifierIsValid($0.rawValue) }) ?? true,
                  let parentPath,
                  path.rawValue.hasPrefix(parentPath.rawValue + "/") else {
                throw ArtifactContractFailure.invalid()
            }
        }
        self.path = path
        self.kind = kind
        self.parentPath = parentPath
        self.originalBundleID = originalBundleID
        self.executablePath = executablePath
        self.executableDigest = executableDigest
        self.infoPlistDigest = infoPlistDigest
        self.entitlementsDigest = entitlementsDigest
        self.resources = resources.sorted { $0.path.rawValue < $1.path.rawValue }
        self.byteCount = byteCount
    }

    public var description: String { "ManifestTarget(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable ENT-12 graph. A manifest identifies parsed content; it does not assert publisher,
/// installed presence, certificate trust or signing authority.
public struct BundleManifest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumTargets = 4_096
    public static let maximumTotalBytes = ArchivePolicy.maximumExpandedBytes

    public let id: ManifestID
    public let artifactID: ArtifactID
    public let revision: UInt64
    public let originalMainBundleID: OriginalBundleID
    public let targets: [ManifestTarget]
    public let platform: ReleasePlatformID
    public let minimumOSVersion: String?
    public let maximumOSVersion: String?
    public let expandedByteCount: UInt64

    public init(
        id: ManifestID,
        artifactID: ArtifactID,
        revision: UInt64,
        originalMainBundleID: OriginalBundleID,
        targets: [ManifestTarget],
        platform: ReleasePlatformID,
        minimumOSVersion: String? = nil,
        maximumOSVersion: String? = nil,
        expandedByteCount: UInt64
    ) throws {
        guard revision > 0,
              !targets.isEmpty,
              targets.count <= Self.maximumTargets,
              expandedByteCount > 0,
              expandedByteCount <= Self.maximumTotalBytes,
              artifactTextIsValid(platform.rawValue, maximumUTF8Count: 64),
              minimumOSVersion.map({ artifactTextIsValid($0, maximumUTF8Count: 64) }) ?? true,
              maximumOSVersion.map({ artifactTextIsValid($0, maximumUTF8Count: 64) }) ?? true else {
            throw ArtifactContractFailure.invalid()
        }

        let targetPaths = targets.map(\.path)
        let foldedPaths = targetPaths.map {
            $0.rawValue.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        let mains = targets.filter { $0.kind == .mainApplication }
        let bundleIDs = targets.compactMap(\.originalBundleID)
        let filePaths = targets.flatMap { [$0.executablePath] + $0.resources.map(\.path) }
        let foldedFilePaths = filePaths.map {
            $0.rawValue.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        guard Set(targetPaths).count == targetPaths.count,
              Set(foldedPaths).count == foldedPaths.count,
              Set(bundleIDs).count == bundleIDs.count,
              Set(filePaths).count == filePaths.count,
              Set(foldedFilePaths).count == foldedFilePaths.count else {
            throw ArtifactContractFailure.invalid()
        }
        let byPath = Dictionary(uniqueKeysWithValues: targets.map { ($0.path, $0) })
        let targetsByteCount = targets.reduce(UInt64(0)) { partial, target in
            let (sum, overflow) = partial.addingReportingOverflow(target.byteCount)
            return overflow ? UInt64.max : sum
        }
        guard mains.count == 1,
              mains.first?.originalBundleID == originalMainBundleID,
              targetsByteCount <= expandedByteCount,
              targets.allSatisfy({ target in
                  guard let parentPath = target.parentPath else { return target.kind == .mainApplication }
                  guard let parent = byPath[parentPath] else { return false }
                  switch target.kind {
                  case .mainApplication:
                      return false
                  case .appExtension:
                      return parent.kind == .mainApplication || parent.kind == .appExtension
                  case .nestedCode:
                      return parent.kind != .nestedCode || target.path.rawValue.hasPrefix(parent.path.rawValue + "/")
                  }
              }) else {
            throw ArtifactContractFailure.invalid()
        }
        self.id = id
        self.artifactID = artifactID
        self.revision = revision
        self.originalMainBundleID = originalMainBundleID
        self.targets = targets.sorted { $0.path.rawValue < $1.path.rawValue }
        self.platform = platform
        self.minimumOSVersion = minimumOSVersion
        self.maximumOSVersion = maximumOSVersion
        self.expandedByteCount = expandedByteCount
    }

    public var description: String { "BundleManifest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exclusive per-operation writable stage. The adapter owns its backing resource and must drain
/// every borrower before deleting or reusing it.
public struct StageLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let source: ArtifactRef
    public let manifestID: ManifestID
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let deadline: MonotonicDeadline
    public let stageRevision: UInt64
    /// Present only on the lease returned by a committed customization result.
    public let appliedCustomizationDigest: ArtifactPlanDigest?

    public init(
        id: UUID,
        source: ArtifactRef,
        manifest: BundleManifest,
        operation: OperationIdentity,
        context: FrozenContext,
        deadline: MonotonicDeadline,
        stageRevision: UInt64,
        issuedAt now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired(operation: operation, scope: context.scope)
        }
        guard context.operationID == operation.operationID,
              source.id == manifest.artifactID,
              source.manifestID == nil || source.manifestID == manifest.id,
              stageRevision > 0 else {
            throw ArtifactContractFailure.stale(operation: operation, scope: context.scope)
        }
        self.id = id
        self.source = source
        manifestID = manifest.id
        self.operation = operation
        self.context = context
        self.deadline = deadline
        self.stageRevision = stageRevision
        appliedCustomizationDigest = nil
    }

    fileprivate func advanced(
        to manifest: BundleManifest,
        revision: UInt64,
        customizationDigest: ArtifactPlanDigest
    ) throws -> Self {
        guard revision > stageRevision else {
            throw ArtifactContractFailure.invalid(operation: operation, scope: context.scope)
        }
        return Self(
            id: id,
            source: source,
            manifestID: manifest.id,
            operation: operation,
            context: context,
            deadline: deadline,
            stageRevision: revision,
            appliedCustomizationDigest: customizationDigest
        )
    }

    private init(
        id: UUID,
        source: ArtifactRef,
        manifestID: ManifestID,
        operation: OperationIdentity,
        context: FrozenContext,
        deadline: MonotonicDeadline,
        stageRevision: UInt64,
        appliedCustomizationDigest: ArtifactPlanDigest?
    ) {
        self.id = id
        self.source = source
        self.manifestID = manifestID
        self.operation = operation
        self.context = context
        self.deadline = deadline
        self.stageRevision = stageRevision
        self.appliedCustomizationDigest = appliedCustomizationDigest
    }

    public func validate(
        operation expectedOperation: OperationIdentity,
        context expectedContext: FrozenContext,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw ArtifactContractFailure.cancelled(operation: operation, scope: context.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired(operation: operation, scope: context.scope)
        }
        guard operation == expectedOperation,
              context == expectedContext,
              context.operationID == operation.operationID else {
            throw ArtifactContractFailure.stale(operation: expectedOperation, scope: expectedContext.scope)
        }
    }

    public var description: String { "StageLease(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CustomizationChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case removeExtension(BundleRelativePath)
    case setDisplayName(target: BundleRelativePath, value: String)
    case applyPropertyList(target: BundleRelativePath, override: M08PropertyListOverride)
    case replaceIcon(target: BundleRelativePath, contentDigest: SHA256Digest)

    fileprivate var target: BundleRelativePath {
        switch self {
        case .removeExtension(let path): path
        case .setDisplayName(let path, _), .replaceIcon(let path, _), .applyPropertyList(let path, _): path
        }
    }

    fileprivate var kindKey: String {
        switch self {
        case .removeExtension: "removeExtension"
        case .setDisplayName: "setDisplayName"
        case .applyPropertyList: "applyPropertyList"
        case .replaceIcon: "replaceIcon"
        }
    }

    public var description: String { "CustomizationChange(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen, bounded candidate transformation. It names requested changes only; the adapter
/// returns a new manifest for changed bytes and keeps the original immutable.
public struct CustomizationPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumChanges = 256

    public let operation: OperationIdentity
    public let sourceManifestID: ManifestID
    public let revision: UInt64
    public let digest: ArtifactPlanDigest
    public let changes: [CustomizationChange]

    public init(
        operation: OperationIdentity,
        manifest: BundleManifest,
        revision: UInt64,
        digest: ArtifactPlanDigest,
        changes: [CustomizationChange]
    ) throws {
        let targetMap = Dictionary(uniqueKeysWithValues: manifest.targets.map { ($0.path, $0) })
        let changeKeys = changes.map { "\($0.target.rawValue.lowercased())|\($0.kindKey)" }
        guard revision > 0,
              changes.count <= Self.maximumChanges,
              Set(changeKeys).count == changeKeys.count,
              changes.allSatisfy({ change in
                  guard let target = targetMap[change.target] else { return false }
                  switch change {
                  case .removeExtension:
                      return target.kind == .appExtension
                  case .setDisplayName(_, let value):
                      return target.kind != .nestedCode && artifactTextIsValid(value, maximumUTF8Count: 256)
                  case .replaceIcon:
                      return target.kind != .nestedCode
                  case .applyPropertyList(let path, let override):
                      return target.kind != .nestedCode && target.originalBundleID == override.bundleIdentifier
                          && !override.values.isEmpty && !override.hasReservedCustomizationKeys
                          && !changes.contains(where: {
                              switch $0 {
                              case .removeExtension(let removed):
                                  path == removed || path.rawValue.hasPrefix(removed.rawValue + "/")
                              case .setDisplayName(let edited, _):
                                  edited == path && override.values["CFBundleDisplayName"] != nil
                              default: false
                              }
                          })
                  }
              }) else {
            throw ArtifactContractFailure.invalid(operation: operation)
        }
        let propertyLists = changes.compactMap { change -> M08PropertyListOverride? in
            if case .applyPropertyList(_, let override) = change { return override }
            return nil
        }
        if !propertyLists.isEmpty {
            _ = try M08ApplicationConfiguration.serializedPropertyListOverridesByteCount(for: propertyLists)
        }
        self.operation = operation
        sourceManifestID = manifest.id
        self.revision = revision
        self.digest = digest
        self.changes = changes
    }

    public var description: String { "CustomizationPlan(<redacted>)" }
    public var debugDescription: String { description }
}

/// Result of customization in the same exclusive stage; it cannot replace the source artifact.
public struct PreparedBundle: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let stageID: UUID
    public let stageRevision: UInt64
    public let sourceArtifactID: ArtifactID
    public let sourceManifestID: ManifestID
    public let planDigest: ArtifactPlanDigest
    public let outputManifest: BundleManifest
    public let resultingStage: StageLease

    public init(
        plan: CustomizationPlan,
        stage: StageLease,
        outputManifest: BundleManifest,
        stageRevision: UInt64
    ) throws {
        let unchangedOutput = outputManifest.artifactID == stage.source.id
            && outputManifest.id == stage.manifestID
        let changedOutput = outputManifest.artifactID != stage.source.id
            && outputManifest.id != stage.manifestID
        guard sameOperation(plan.operation, stage.operation),
              plan.sourceManifestID == stage.manifestID,
              stageRevision > stage.stageRevision,
              (plan.changes.isEmpty ? unchangedOutput : changedOutput) else {
            throw ArtifactContractFailure.stale(operation: plan.operation, scope: stage.context.scope)
        }
        operation = plan.operation
        stageID = stage.id
        self.stageRevision = stageRevision
        sourceArtifactID = stage.source.id
        sourceManifestID = stage.manifestID
        planDigest = plan.digest
        self.outputManifest = outputManifest
        resultingStage = try stage.advanced(
            to: outputManifest,
            revision: stageRevision,
            customizationDigest: plan.digest
        )
    }

    public var description: String { "PreparedBundle(<redacted>)" }
    public var debugDescription: String { description }
}

public enum VerificationDimension: String, CaseIterable, Hashable, Sendable {
    case structure
    case codeDirectory
    case resources
    case cms
    case entitlements
    case requirements
    case externalTrust
    case deviceAcceptance

    public static let mandatoryLocal: Set<Self> = [
        .structure, .codeDirectory, .resources, .cms, .entitlements, .requirements
    ]
}

public enum VerificationStatus: String, CaseIterable, Hashable, Sendable {
    case notEvaluated
    case passed
    case failed
    case unavailable
    case notApplicable
}

/// Redacted per-dimension verifier result; raw replies, messages, certificate material and paths
/// are excluded.
public struct VerificationFinding: Hashable, Sendable {
    public let dimension: VerificationDimension
    public let status: VerificationStatus
    public let evidence: RedactedEvidence?
    public let failureCode: FailureCode?

    public init(
        dimension: VerificationDimension,
        status: VerificationStatus,
        evidence: RedactedEvidence? = nil,
        failureCode: FailureCode? = nil
    ) throws {
        guard (status == .passed) == (evidence != nil),
              (status == .failed) == (failureCode != nil) else {
            throw ArtifactContractFailure.invalid()
        }
        self.dimension = dimension
        self.status = status
        self.evidence = evidence
        self.failureCode = failureCode
    }
}

/// Mandatory checks cannot be removed by caller policy toggles.
public struct VerificationPolicy: Hashable, Sendable {
    public let revision: UInt64
    public let requiredDimensions: Set<VerificationDimension>

    public init(
        revision: UInt64,
        requiredDimensions: Set<VerificationDimension> = VerificationDimension.mandatoryLocal
    ) throws {
        guard revision > 0,
              VerificationDimension.mandatoryLocal.isSubset(of: requiredDimensions) else {
            throw ArtifactContractFailure.invalid()
        }
        self.revision = revision
        self.requiredDimensions = requiredDimensions
    }
}

/// One verifier result for exact immutable output bytes and policy revision.
public struct VerificationReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let artifactID: ArtifactID
    public let manifestID: ManifestID?
    public let policyRevision: UInt64
    public let requiredDimensions: Set<VerificationDimension>
    public let findings: [VerificationFinding]

    public var isLocallyVerified: Bool {
        VerificationDimension.mandatoryLocal.allSatisfy { dimension in
            guard let finding = findings.first(where: { $0.dimension == dimension }),
                  finding.status == .passed,
                  let evidence = finding.evidence else { return false }
            if dimension == .codeDirectory || dimension == .cms || dimension == .requirements {
                return evidence.level == .cryptographicallyVerified
            }
            return evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified
        }
    }

    public var hasFailure: Bool { findings.contains(where: { $0.status == .failed }) }

    public var satisfiesPolicy: Bool {
        requiredDimensions.allSatisfy { dimension in
            guard let finding = findings.first(where: { $0.dimension == dimension }),
                  finding.status == .passed,
                  let evidence = finding.evidence else { return false }
            switch dimension {
            case .codeDirectory, .cms, .requirements:
                return evidence.level == .cryptographicallyVerified
            case .structure, .resources, .entitlements, .externalTrust, .deviceAcceptance:
                return evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified
            }
        }
    }

    public init(artifact: ArtifactRef, policy: VerificationPolicy, findings: [VerificationFinding]) throws {
        let dimensions = findings.map(\.dimension)
        guard findings.count <= VerificationDimension.allCases.count,
              Set(dimensions).count == dimensions.count,
              policy.requiredDimensions.isSubset(of: Set(dimensions)) else {
            throw ArtifactContractFailure.invalid()
        }
        artifactID = artifact.id
        manifestID = artifact.manifestID
        policyRevision = policy.revision
        requiredDimensions = policy.requiredDimensions
        self.findings = findings.sorted { $0.dimension.rawValue < $1.dimension.rawValue }
    }

    public var description: String { "VerificationReport(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SigningProfileBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let targetPath: BundleRelativePath
    public let profileID: ProfileID

    public init(targetPath: BundleRelativePath, profileID: ProfileID) {
        self.targetPath = targetPath
        self.profileID = profileID
    }

    public var description: String { "SigningProfileBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen signer/profile/customization choices for one manifest and attempt.
public struct SigningPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let sourceArtifactID: ArtifactID
    public let manifestID: ManifestID
    public let artifactPlanDigest: ArtifactPlanDigest
    public let profileSet: ProfileSet
    public let identitySelection: IdentitySelection
    public let customizationDigest: ArtifactPlanDigest?
    public let enginePolicyRevision: UInt64
    public let profileBindings: [SigningProfileBinding]

    public init(
        operation: OperationIdentity,
        context: FrozenContext,
        originalArtifact: ArtifactRef,
        manifest: BundleManifest,
        artifactPlanDigest: ArtifactPlanDigest,
        profileSet: ProfileSet,
        identitySelection: IdentitySelection,
        customizationDigest: ArtifactPlanDigest? = nil,
        enginePolicyRevision: UInt64
    ) throws {
        let expectedTargets = Set(manifest.targets.filter {
            $0.kind == .mainApplication || $0.kind == .appExtension
        }.map(\.path))
        let assignedTargets = Set(profileSet.assignments.map(\.targetPath))
        let mainTargets = Set(manifest.targets.filter { $0.kind == .mainApplication }.map(\.path))
        // An approved extension-removal customization retains the immutable
        // original manifest. The advanced stage binds the customization digest,
        // and the contained signer still requires exact profiles for its live graph.
        let targetCoverage = assignedTargets == expectedTargets ||
            (customizationDigest != nil && assignedTargets.isSubset(of: expectedTargets) &&
             mainTargets.isSubset(of: assignedTargets))
        let scopeTeam = context.scope.accountID.flatMap { accountID in
            context.scope.teamID.map { AccountTeamKey(accountID: accountID, appleTeamID: $0) }
        }
        guard context.operationID == operation.operationID,
              originalArtifact.manifestID == nil || originalArtifact.manifestID == manifest.id,
              manifest.artifactID == originalArtifact.id,
              context.planDigests.artifact == artifactPlanDigest,
              profileSet.operation == operation,
              profileSet.scope.scope == context.scope,
              profileSet.scope.generations == context.generations,
              profileSet.planRevision == context.planDigests.profile,
              profileSet.receipt.outcome == .confirmed,
              profileSet.receipt.certainty == .confirmed,
              profileSet.receipt.recovery == .none,
              !expectedTargets.isEmpty,
              targetCoverage,
              scopeTeam != nil,
              profileSet.scope.accountID == scopeTeam?.accountID,
              profileSet.scope.teamID == scopeTeam?.appleTeamID,
              identitySelection.signingKey.accountTeam == scopeTeam,
              profileSet.assignments.allSatisfy({
                  $0.profile.certificateIDs.contains(identitySelection.signingKey.certificateID)
              }),
              enginePolicyRevision > 0 else {
            throw ArtifactContractFailure.stale(operation: operation, scope: context.scope)
        }
        try identitySelection.validate(context: context)
        self.operation = operation
        self.context = context
        sourceArtifactID = originalArtifact.id
        manifestID = manifest.id
        self.artifactPlanDigest = artifactPlanDigest
        self.profileSet = profileSet
        self.identitySelection = identitySelection
        self.customizationDigest = customizationDigest
        self.enginePolicyRevision = enginePolicyRevision
        profileBindings = profileSet.assignments.map {
            SigningProfileBinding(targetPath: $0.targetPath, profileID: $0.profile.profileID)
        }
    }

    public func validate(stage: StageLease, identity: SigningLease, at now: MonotonicInstant) throws {
        try stage.validate(operation: operation, context: context, at: now)
        let stageMatchesCustomization: Bool
        if let customizationDigest {
            stageMatchesCustomization = stage.appliedCustomizationDigest == customizationDigest
        } else {
            stageMatchesCustomization = stage.appliedCustomizationDigest == nil
                && stage.manifestID == manifestID
        }
        guard stageMatchesCustomization,
              stage.source.id == sourceArtifactID,
              stage.source.manifestID == nil || stage.source.manifestID == manifestID,
              identity.selection == identitySelection,
              identity.operation == operation,
              identity.context == context else {
            throw ArtifactContractFailure.stale(operation: operation, scope: context.scope)
        }
        try identity.validate(
            selection: identitySelection,
            operation: operation,
            context: context,
            at: now
        )
    }

    public var description: String { "SigningPlan(<redacted>)" }
    public var debugDescription: String { description }
}

/// ENT-19 signed output metadata. The original payload and signer reference stay independent.
/// A verification report can be attached only when it names these exact output bytes.
public struct SigningArtifact: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: SigningArtifactID
    public let artifact: ArtifactRef
    public let operation: OperationIdentity
    public let parentArtifactID: ArtifactID
    public let inputManifestID: ManifestID
    public let certificateID: CertificateID
    public let profileBindings: [SigningProfileBinding]
    public let signingPlanDigest: ArtifactPlanDigest
    public let verificationReport: VerificationReport?

    public init(
        id: SigningArtifactID,
        artifact: ArtifactRef,
        plan: SigningPlan,
        verificationReport: VerificationReport? = nil
    ) throws {
        guard id.contentDigest.digest == artifact.id.digest.digest,
              artifact.manifestID != nil,
              verificationReport.map({ $0.artifactID == artifact.id && $0.manifestID == artifact.manifestID }) ?? true else {
            throw ArtifactContractFailure.invalid(operation: plan.operation, scope: plan.context.scope)
        }
        self.init(
            id: id,
            artifact: artifact,
            operation: plan.operation,
            parentArtifactID: plan.sourceArtifactID,
            inputManifestID: plan.manifestID,
            certificateID: plan.identitySelection.signingKey.certificateID,
            profileBindings: plan.profileBindings,
            signingPlanDigest: plan.artifactPlanDigest,
            verificationReport: verificationReport
        )
    }

    /// Restores the complete immutable artifact value from its persisted public fields.
    /// This does not restore a SigningPlan or authorize signing; it revalidates the value-level
    /// invariants that are derivable from the artifact itself.
    public init(
        restoring id: SigningArtifactID,
        artifact: ArtifactRef,
        operation: OperationIdentity,
        parentArtifactID: ArtifactID,
        inputManifestID: ManifestID,
        certificateID: CertificateID,
        profileBindings: [SigningProfileBinding],
        signingPlanDigest: ArtifactPlanDigest,
        verificationReport: VerificationReport?
    ) throws {
        guard id.contentDigest.digest == artifact.id.digest.digest,
              artifact.manifestID != nil,
              !profileBindings.isEmpty,
              Set(profileBindings.map(\.targetPath)).count == profileBindings.count,
              verificationReport.map({
                  $0.artifactID == artifact.id && $0.manifestID == artifact.manifestID
              }) ?? true else {
            throw ArtifactContractFailure.invalid(operation: operation)
        }
        self.init(
            id: id,
            artifact: artifact,
            operation: operation,
            parentArtifactID: parentArtifactID,
            inputManifestID: inputManifestID,
            certificateID: certificateID,
            profileBindings: profileBindings,
            signingPlanDigest: signingPlanDigest,
            verificationReport: verificationReport
        )
    }

    private init(
        id: SigningArtifactID,
        artifact: ArtifactRef,
        operation: OperationIdentity,
        parentArtifactID: ArtifactID,
        inputManifestID: ManifestID,
        certificateID: CertificateID,
        profileBindings: [SigningProfileBinding],
        signingPlanDigest: ArtifactPlanDigest,
        verificationReport: VerificationReport?
    ) {
        self.id = id
        self.artifact = artifact
        self.operation = operation
        self.parentArtifactID = parentArtifactID
        self.inputManifestID = inputManifestID
        self.certificateID = certificateID
        self.profileBindings = profileBindings
        self.signingPlanDigest = signingPlanDigest
        self.verificationReport = verificationReport
    }

    public func recording(_ report: VerificationReport) throws -> Self {
        guard report.artifactID == artifact.id, report.manifestID == artifact.manifestID else {
            throw ArtifactContractFailure.stale(operation: operation)
        }
        return Self(
            id: id,
            artifact: artifact,
            operation: operation,
            parentArtifactID: parentArtifactID,
            inputManifestID: inputManifestID,
            certificateID: certificateID,
            profileBindings: profileBindings,
            signingPlanDigest: signingPlanDigest,
            verificationReport: report
        )
    }

    public var isLocallyVerified: Bool { verificationReport?.satisfiesPolicy == true }
    public var description: String { "SigningArtifact(<redacted>)" }
    public var debugDescription: String { description }
}

public enum PackageFormat: String, CaseIterable, Hashable, Sendable {
    case ipa
    case applicationBundleArchive
}

public enum ArtifactExportDestination: String, CaseIterable, Hashable, Sendable {
    case shareBridge
    case documentPicker
}

/// User-approved destination and bounded validity for an IPA export. It does not contain a path,
/// recipient URL or secret; the adapter obtains the destination capability at handoff.
public struct ArtifactExportPolicy: Hashable, Sendable {
    public let recipientID: UUID
    public let destination: ArtifactExportDestination
    public let format: PackageFormat
    public let explicitConsent: Bool
    public let deadline: MonotonicDeadline

    public init(
        recipientID: UUID,
        destination: ArtifactExportDestination,
        format: PackageFormat,
        explicitConsent: Bool,
        deadline: MonotonicDeadline
    ) throws {
        guard explicitConsent else { throw ArtifactContractFailure.make(.userRejected, domain: .authorization) }
        self.recipientID = recipientID
        self.destination = destination
        self.format = format
        self.explicitConsent = explicitConsent
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw ArtifactContractFailure.cancelled()
        }
        guard !deadline.isExpired(at: now) else {
            throw ArtifactContractFailure.expired()
        }
    }
}

/// Standalone signing request retains the original artifact, customization and exact signing plan.
public struct SigningExportRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let originalArtifact: ArtifactRef
    public let customizationPlan: CustomizationPlan
    public let signingPlan: SigningPlan
    public let exportPolicy: ArtifactExportPolicy

    public init(
        originalArtifact: ArtifactRef,
        customizationPlan: CustomizationPlan,
        signingPlan: SigningPlan,
        exportPolicy: ArtifactExportPolicy
    ) throws {
        guard originalArtifact.id == signingPlan.sourceArtifactID,
              originalArtifact.manifestID == nil
                  || originalArtifact.manifestID == customizationPlan.sourceManifestID,
              signingPlan.manifestID == customizationPlan.sourceManifestID,
              sameOperation(customizationPlan.operation, signingPlan.operation),
              signingPlan.customizationDigest == customizationPlan.digest else {
            throw ArtifactContractFailure.stale(operation: signingPlan.operation, scope: signingPlan.context.scope)
        }
        self.originalArtifact = originalArtifact
        self.customizationPlan = customizationPlan
        self.signingPlan = signingPlan
        self.exportPolicy = exportPolicy
    }

    public var description: String { "SigningExportRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CollectionRetentionReason: String, CaseIterable, Hashable, Sendable {
    case activeLease
    case lastGood
    case recoveryInput
    case activeOperation
    case unknownReference
}

/// Bounded collector selection uses artifact IDs and an index revision, never arbitrary paths.
public struct CollectionRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumCandidates = 10_000

    public let scope: Scope
    public let expectedIndexRevision: UInt64
    public let candidateIDs: [ArtifactID]
    public let preserveIDs: Set<ArtifactID>
    public let maximumBytesToReclaim: UInt64

    public init(
        scope: Scope,
        expectedIndexRevision: UInt64,
        candidateIDs: [ArtifactID],
        preserveIDs: Set<ArtifactID>,
        maximumBytesToReclaim: UInt64
    ) throws {
        guard expectedIndexRevision > 0,
              candidateIDs.count <= Self.maximumCandidates,
              Set(candidateIDs).count == candidateIDs.count,
              preserveIDs.isSubset(of: Set(candidateIDs)),
              maximumBytesToReclaim > 0 else {
            throw ArtifactContractFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.expectedIndexRevision = expectedIndexRevision
        self.candidateIDs = candidateIDs
        self.preserveIDs = preserveIDs
        self.maximumBytesToReclaim = maximumBytesToReclaim
    }

    public var description: String { "CollectionRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CollectedArtifact: Hashable, Sendable {
    public let id: ArtifactID
    public let byteCount: UInt64

    public init(id: ArtifactID, byteCount: UInt64) throws {
        guard byteCount > 0 else { throw ArtifactContractFailure.invalid() }
        self.id = id
        self.byteCount = byteCount
    }
}

public struct RetainedArtifact: Hashable, Sendable {
    public let id: ArtifactID
    public let reason: CollectionRetentionReason

    public init(id: ArtifactID, reason: CollectionRetentionReason) {
        self.id = id
        self.reason = reason
    }
}

/// Evidence for one collection attempt. Confirmed means every candidate has a disposition and
/// deleted bytes remain within the request's bound; partial/unknown never imply full success.
public struct CollectionReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let indexRevision: UInt64
    public let deleted: [CollectedArtifact]
    public let retained: [RetainedArtifact]
    public let certainty: EffectCertainty
    public let failures: [Failure]

    public var bytesReclaimed: UInt64 {
        deleted.reduce(UInt64(0)) { partial, item in
            let (sum, overflow) = partial.addingReportingOverflow(item.byteCount)
            return overflow ? UInt64.max : sum
        }
    }

    public init(
        request: CollectionRequest,
        indexRevision: UInt64,
        deleted: [CollectedArtifact],
        retained: [RetainedArtifact],
        certainty: EffectCertainty,
        failures: [Failure] = []
    ) throws {
        let deletedIDs = Set(deleted.map(\.id))
        let retainedIDs = Set(retained.map(\.id))
        let resolved = deletedIDs.union(retainedIDs)
        let (total, overflow) = deleted.reduce((UInt64(0), false)) { result, item in
            let (next, didOverflow) = result.0.addingReportingOverflow(item.byteCount)
            return (next, result.1 || didOverflow)
        }
        let fullyConfirmed = failures.isEmpty && resolved == Set(request.candidateIDs)
        guard indexRevision >= request.expectedIndexRevision,
              failures.count <= CollectionRequest.maximumCandidates,
              deleted.count + retained.count <= request.candidateIDs.count,
              deletedIDs.count == deleted.count,
              retainedIDs.count == retained.count,
              deletedIDs.isDisjoint(with: retainedIDs),
              deletedIDs.isDisjoint(with: request.preserveIDs),
              resolved.isSubset(of: Set(request.candidateIDs)),
              !overflow,
              total <= request.maximumBytesToReclaim,
              (certainty == .confirmed) == fullyConfirmed else {
            throw ArtifactContractFailure.invalid(scope: request.scope)
        }
        scope = request.scope
        self.indexRevision = indexRevision
        self.deleted = deleted
        self.retained = retained
        self.certainty = certainty
        self.failures = failures
    }

    public var description: String { "CollectionReport(<redacted>)" }
    public var debugDescription: String { description }
}

/// M08 Domain surface. Effects, native engines, persistence and lease mechanics remain behind
/// injected owner adapters.
public protocol ArtifactsPort: OperationObservationPort {
    func submitExport(_ request: SigningExportRequest, idempotencyKey: RequestID) async throws -> OperationHandle
    func acquire(_ input: AcquisitionSpec, policy: AcquisitionPolicy) async throws -> ArtifactLease
    func inspect(_ artifact: ArtifactRef, policy: ArchivePolicy) async throws -> BundleManifest
    func stage(_ artifact: ArtifactRef, operation: OperationID) async throws -> StageLease
    func customize(_ plan: CustomizationPlan, stage: StageLease) async throws -> PreparedBundle
    func sign(_ plan: SigningPlan, stage: StageLease, identity: SigningLease) async throws -> SigningArtifact
    func verify(_ artifact: ArtifactRef, policy: VerificationPolicy) async throws -> VerificationReport
    /// Implementations must reject outputs that do not satisfy their mandatory local verification
    /// policy and must keep the last-good package if packaging or cleanup is partial/unknown.
    func package(_ signed: SigningArtifact, format: PackageFormat) async throws -> ArtifactLease
    func release(_ lease: ArtifactLease) async
    func collect(_ request: CollectionRequest) async throws -> CollectionReport
}
