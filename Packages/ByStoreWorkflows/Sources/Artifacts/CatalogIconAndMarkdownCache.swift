import ByStoreDomain
import CryptoKit
import Foundation

public enum CatalogCacheContentKind: String, Hashable, Sendable {
    case icon = "catalog-icon"
    case screenshot = "catalog-screenshot"
    case markdown = "catalog-markdown"

    public var artifactKind: ArtifactKindID { ArtifactKindID(rawValue: rawValue) }
}

/// Binds the exact resource URL and content independently within the selected source.
/// A URL may contain a private query, so the cache key keeps only its normalized digest.
public struct CatalogCacheContentKey: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceID: SourceID
    public let kind: CatalogCacheContentKind
    public let urlDigest: ByStoreDomain.SHA256Digest
    public let urlNormalizerRevision: UInt16
    public let contentDigest: ArtifactContentDigest

    public init(sourceID: SourceID, url: URL, kind: CatalogCacheContentKind, contentDigest: ArtifactContentDigest) throws {
        let identity = try SourceURLIdentity(normalizing: url)
        self.sourceID = sourceID
        self.kind = kind
        urlDigest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(identity.normalizedURL.rawValue.utf8))))
        urlNormalizerRevision = identity.normalizerRevision
        self.contentDigest = contentDigest
    }

    public var description: String { "CatalogCacheContentKey(<redacted>)" }
    public var debugDescription: String { description }
}

/// The catalog owner ties its selected revision and accessible presentation to the exact
/// M08 resource. M08 continues to own the bytes.
public struct CatalogCachedContent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: CatalogCacheContentKey
    public let revision: CatalogRevision
    public let rootID: UUID
    public let artifact: ArtifactRef
    public let accessibilityLabel: CatalogText?

    public init(key: CatalogCacheContentKey, revision: CatalogRevision, rootID: UUID, artifact: ArtifactRef,
                accessibilityLabel: CatalogText? = nil) throws {
        guard key.sourceID == revision.sourceID, artifact.id.kind == key.kind.artifactKind,
              artifact.id.digest == key.contentDigest, key.kind == .markdown || accessibilityLabel != nil else {
            throw catalogCacheFailure(.invalidInput)
        }
        self.key = key
        self.revision = revision
        self.rootID = rootID
        self.artifact = artifact
        self.accessibilityLabel = accessibilityLabel
    }

    public var description: String { "CatalogCachedContent(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CatalogCachedValue<Icon: Sendable>: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case icon(Icon, accessibilityLabel: CatalogText)
    case screenshot(Icon, accessibilityLabel: CatalogText)
    /// Validated UTF-8 input to the existing catalog Markdown presentation.
    case markdown(CatalogText)

    public var description: String { "CatalogCachedValue(<redacted>)" }
    public var debugDescription: String { description }
}

/// Runs cache access with the live catalog observation and the original M08 borrower's lease.
/// The caller can keep the borrow for the lifetime of an active display.
public actor CatalogIconAndMarkdownCache<Icon: Sendable> {
    public typealias Observe = @Sendable (CatalogRequestContext) async throws
        -> (context: CatalogRequestContext, observation: CatalogObservation)
    public typealias Read = @Sendable (ProtectedFileReference, CatalogRequestContext, Int) async throws -> Data
    public typealias Publish = @Sendable (ArtifactRef, ProtectedFileReference, OriginalPayloadRequest, StoreRevision, UUID) async throws -> ArtifactRef

    let rootID: UUID
    private let cache: OriginalPayloadCache
    private let observe: Observe
    private let read: Read
    private let publish: Publish
    private let decodeIcon: @Sendable (Data) throws -> Icon
    let maximumImageBytes: Int
    private let clock: any MonotonicClock

    public init(rootID: UUID, owner: any OriginalPayloadOwnerPort, clock: any MonotonicClock, maximumIconBytes: Int,
                observe: @escaping Observe, read: @escaping Read, publish: @escaping Publish,
                decodeIcon: @escaping @Sendable (Data) throws -> Icon) throws {
        guard maximumIconBytes > 0, UInt64(maximumIconBytes) <= ArchivePolicy.maximumStreamingBufferBytes else {
            throw catalogCacheFailure(.invalidInput)
        }
        self.rootID = rootID
        cache = OriginalPayloadCache(owner: owner, clock: clock)
        self.observe = observe
        self.read = read
        self.publish = publish
        self.decodeIcon = decodeIcon
        maximumImageBytes = maximumIconBytes
        self.clock = clock
    }

    /// Validates a protected candidate before its owner can make a new M08 original visible.
    /// The catalog owner publishes its association only after receiving this exact reference.
    public func remember(_ content: CatalogCachedContent, file: ProtectedFileReference, context: CatalogRequestContext,
                         expected: StoreRevision, batchID: UUID) async throws -> CatalogCachedContent {
        let request = try request(for: content, expected: content.key, context: context)
        guard expected.scope == request.scope, expected.generations == request.generations, file.operation == request.operation else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        try check(file, for: content, context: context)
        guard try await freshness(for: content.revision, context: context) == .current else {
            throw catalogCacheFailure(.unavailable, context: context)
        }
        _ = try await validatedBytes(file, for: content, context: context)
        guard try await freshness(for: content.revision, context: context) == .current else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        let saved = try await publish(content.artifact, file, request, expected, batchID)
        guard saved.id == request.artifactID, saved.byteCount == request.byteCount,
              try await freshness(for: content.revision, context: context) == .current else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        return try CatalogCachedContent(key: content.key, revision: content.revision, rootID: content.rootID,
                                        artifact: saved, accessibilityLabel: content.accessibilityLabel)
    }

    public func withCached<Result: Sendable>(
        _ content: CatalogCachedContent, expected: CatalogCacheContentKey, context: CatalogRequestContext,
        use: @Sendable (CatalogCachedValue<Icon>, CatalogFreshness) async throws -> Result
    ) async throws -> Result? {
        let request = try request(for: content, expected: expected, context: context)
        guard try await freshness(for: content.revision, context: context) != .unavailable else { return nil }
        return try await cache.withOriginal(request) { original in
            guard case .file(let file) = original.resource.reference else {
                throw catalogCacheFailure(.integrityFailure, context: context)
            }
            try await self.check(file, for: content, context: context)
            let value = try await self.validatedBytes(file, for: content, context: context)
            let freshness = try await self.freshness(for: content.revision, context: context)
            guard freshness != .unavailable else { throw catalogCacheFailure(.unavailable, context: context) }
            return try await use(value, freshness)
        }
    }

    private func request(for content: CatalogCachedContent, expected: CatalogCacheContentKey,
                         context: CatalogRequestContext) throws -> OriginalPayloadRequest {
        guard content.key == expected, content.rootID == rootID, context.scope.sourceID == expected.sourceID,
              content.revision.sourceGeneration == context.sourceGeneration else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        guard content.artifact.byteCount <= UInt64(limit(content.key.kind)) else {
            throw catalogCacheFailure(.invalidInput, context: context)
        }
        let request = try OriginalPayloadRequest(artifactID: content.artifact.id, byteCount: content.artifact.byteCount,
            operation: context.operation, scope: context.scope, generations: context.generations, deadline: context.deadline)
        try request.validate(at: clock.now())
        return request
    }

    func freshness(for revision: CatalogRevision, context: CatalogRequestContext) async throws -> CatalogFreshness {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
                             currentSourceGeneration: revision.sourceGeneration, at: clock.now())
        guard revision.sourceID == context.scope.sourceID else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        let current = try await observe(context)
        let observation = current.observation
        guard observation.sourceID == revision.sourceID, context.operation == current.context.operation else {
            throw catalogCacheFailure(.staleGeneration, context: context)
        }
        try context.validate(currentScope: current.context.scope, currentGenerations: current.context.generations,
                             currentSourceGeneration: current.context.sourceGeneration, at: clock.now())
        guard observation.freshness != .unavailable else { return .unavailable }
        guard observation.lastGoodRevision == revision else { throw catalogCacheFailure(.staleGeneration, context: context) }
        return observation.freshness
    }

    private func check(_ file: ProtectedFileReference, for content: CatalogCachedContent, context: CatalogRequestContext) throws {
        guard file.owner == .artifacts, file.rootID == rootID, file.scope == context.scope, file.generations == context.generations,
              file.revision == 2, file.id == content.artifact.storageReferenceID, file.digest == content.key.contentDigest.digest,
              file.byteCount == content.artifact.byteCount else {
            throw catalogCacheFailure(.integrityFailure, context: context)
        }
    }

    private func validatedBytes(_ file: ProtectedFileReference, for content: CatalogCachedContent,
                                context: CatalogRequestContext) async throws -> CatalogCachedValue<Icon> {
        let bound = limit(content.key.kind)
        let bytes: Data
        do {
            bytes = try await read(file, context, bound)
        } catch {
            throw Failure.normalized(error, as: .init(domain: .artifact, code: .persistenceFailure,
                phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        try context.validate(currentScope: file.scope, currentGenerations: file.generations,
                             currentSourceGeneration: content.revision.sourceGeneration, at: clock.now())
        guard bytes.count <= bound, UInt64(bytes.count) == file.byteCount,
              Data(SHA256.hash(data: bytes)) == file.digest.bytes else {
            throw catalogCacheFailure(.integrityFailure, context: context)
        }
        switch content.key.kind {
        case .icon, .screenshot:
            guard let label = content.accessibilityLabel else { throw catalogCacheFailure(.invalidInput, context: context) }
            let image = try decodeIcon(bytes)
            return content.key.kind == .icon ? .icon(image, accessibilityLabel: label)
                : .screenshot(image, accessibilityLabel: label)
        case .markdown:
            guard let string = String(data: bytes, encoding: .utf8) else {
                throw catalogCacheFailure(.invalidInput, context: context)
            }
            return try .markdown(CatalogText(string))
        }
    }

    private func limit(_ kind: CatalogCacheContentKind) -> Int {
        kind == .markdown ? CatalogText.maximumUTF8Count : maximumImageBytes
    }
}

private func catalogCacheFailure(_ code: FailureCode, context: CatalogRequestContext? = nil) -> Failure {
    Failure(classification: .init(domain: .artifact, code: code, phase: .validating, retry: .never,
        effectCertainty: .unavailable, recoveryAction: .none), operationID: context?.operation.operationID,
        attemptID: context?.operation.attemptID, scope: context?.scope)
}
