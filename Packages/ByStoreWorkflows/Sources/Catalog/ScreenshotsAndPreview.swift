import ByStoreDomain

/// One presentation choice in the source application's frozen screenshot order.
public struct CatalogScreenshotPage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let application: SourceApplicationKey
    public let revision: CatalogRevision
    public let artwork: CatalogArtwork
    public let device: CatalogScreenshotDevice
    public let declaredWidth: Int16?
    public let declaredHeight: Int16?
    public let index: Int
    public let accessibilityLabel: CatalogText

    /// Prefer the current device's screenshots and use the original order when that device has none.
    public static func preferred(for application: SourceApplication, device: CatalogScreenshotDevice,
                                 decoded: [DecodedCatalogScreenshot]? = nil) throws -> [Self] {
        let screenshots = decoded ?? application.screenshots.map {
            DecodedCatalogScreenshot(artwork: $0, device: .iphone, width: nil, height: nil)
        }
        guard screenshots.map(\.artwork) == application.screenshots else {
            throw screenshotFailure(.staleGeneration)
        }
        let preferred = screenshots.filter { $0.device == device }
        return try (preferred.isEmpty ? screenshots : preferred).enumerated().map { index, screenshot in
            try Self(application: application.key, revision: application.revision, artwork: screenshot.artwork,
                device: screenshot.device, declaredWidth: screenshot.width, declaredHeight: screenshot.height, index: index,
                accessibilityLabel: screenshot.artwork.accessibilityLabel ?? CatalogText("Screenshot \(index + 1)"))
        }
    }

    public var description: String { "CatalogScreenshotPage(<redacted>)" }
    public var debugDescription: String { description }
}

/// The accessible preview uses measured dimensions from the validated image.
public struct CatalogScreenshotPreview<Image: Sendable>: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let page: CatalogScreenshotPage
    public let image: Image
    public let width: Int
    public let height: Int
    public let freshness: CatalogFreshness
    public let content: CatalogCachedContent

    public var description: String { "CatalogScreenshotPreview(<redacted>)" }
    public var debugDescription: String { description }
}

/// M09 supplies the selected revision and the cache association, while M08 owns acquisition and protected bytes.
public struct ScreenshotsAndPreview<Image: Sendable>: Sendable {
    public typealias Capture = @Sendable (AcquisitionSpec, AcquisitionPolicy, StoreRevision,
        @escaping @Sendable () async throws -> Void) async throws -> ArtifactLease

    private let cache: CatalogIconAndMarkdownCache<Image>
    private let clock: any MonotonicClock
    private let capture: Capture
    private let dimensions: @Sendable (Image) -> (width: Int, height: Int)

    public init(cache: CatalogIconAndMarkdownCache<Image>, clock: any MonotonicClock,
                dimensions: @escaping @Sendable (Image) -> (width: Int, height: Int), capture: @escaping Capture) {
        self.cache = cache
        self.clock = clock
        self.dimensions = dimensions
        self.capture = capture
    }

    public func open(_ page: CatalogScreenshotPage, context: CatalogRequestContext, cached: CatalogCachedContent?,
                     download: DownloadIdentity, expected: StoreRevision, policy: AcquisitionPolicy) async throws
        -> CatalogScreenshotPreview<Image>? {
        try context.validate(currentScope: expected.scope, currentGenerations: expected.generations,
                             currentSourceGeneration: page.revision.sourceGeneration, at: clock.now())
        guard context.scope.sourceID == page.application.sourceID else {
            throw screenshotFailure(.staleGeneration, context: context)
        }
        if let cached, let result = try await preview(page, content: cached, context: context) {
            return result
        }
        guard try await cache.freshness(for: page.revision, context: context) == .current else { return nil }

        let request = try AcquisitionSpec(download: download, operation: context.operation, scope: context.scope,
            generations: context.generations, source: .remote(page.artwork.url), deadline: context.deadline)
        let boundedPolicy = try AcquisitionPolicy(
            maximumCompressedBytes: min(policy.maximumCompressedBytes, UInt64(cache.maximumImageBytes)),
            maximumRedirects: policy.maximumRedirects, maximumElapsedNanoseconds: policy.maximumElapsedNanoseconds,
            httpOriginConsent: policy.httpOriginConsent)
        try request.validate(policy: boundedPolicy, operation: context.operation, scope: context.scope,
                             generations: context.generations, at: clock.now())
        let acquired = try await capture(request, boundedPolicy, expected) {
            guard try await cache.freshness(for: page.revision, context: context) == .current else {
                throw screenshotFailure(.staleGeneration, context: context)
            }
        }
        try acquired.validate(operation: context.operation, scope: context.scope,
                              generations: context.generations, at: clock.now())
        guard acquired.deadline.instant <= context.deadline.instant else {
            throw screenshotFailure(.staleGeneration, context: context)
        }
        let key = try contentKey(for: page, artifact: acquired.artifact)
        let content = try CatalogCachedContent(key: key, revision: page.revision, rootID: cache.rootID,
                                              artifact: acquired.artifact, accessibilityLabel: page.accessibilityLabel)
        return try await preview(page, content: content, context: context)
    }

    private func preview(_ page: CatalogScreenshotPage, content: CatalogCachedContent, context: CatalogRequestContext) async throws
        -> CatalogScreenshotPreview<Image>? {
        guard content.revision == page.revision else {
            throw screenshotFailure(.staleGeneration, context: context)
        }
        let key = try contentKey(for: page, artifact: content.artifact)
        let rendition = try await cache.withCached(content, expected: key, context: context) { value, _ in
            guard case .screenshot(let image, _) = value else {
                throw screenshotFailure(.integrityFailure, context: context)
            }
            return image
        }
        guard let rendition else { return nil }
        let freshness = try await cache.freshness(for: page.revision, context: context)
        guard freshness != .unavailable else { return nil }
        let size = dimensions(rendition)
        guard size.width > 0, size.height > 0 else {
            throw screenshotFailure(.invalidInput, context: context)
        }
        return CatalogScreenshotPreview(page: page, image: rendition, width: size.width, height: size.height,
                                        freshness: freshness, content: content)
    }

    private func contentKey(for page: CatalogScreenshotPage, artifact: ArtifactRef) throws -> CatalogCacheContentKey {
        try CatalogCacheContentKey(sourceID: page.application.sourceID, url: page.artwork.url,
                                   kind: .screenshot, contentDigest: artifact.id.digest)
    }
}

private func screenshotFailure(_ code: FailureCode, context: CatalogRequestContext? = nil) -> Failure {
    Failure(classification: .init(domain: .artifact, code: code, phase: .validating, retry: .never,
        effectCertainty: .unavailable, recoveryAction: .none), operationID: context?.operation.operationID,
        attemptID: context?.operation.attemptID, scope: context?.scope)
}
