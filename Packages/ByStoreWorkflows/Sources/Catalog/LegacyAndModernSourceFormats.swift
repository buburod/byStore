@_spi(BoundedInput) import ByStoreDomain
import CryptoKit
import Foundation

/// A complete scoped decode. The original, bounded bytes retain optional and dormant
/// wire fields exactly. They are evidence for M09 and carry no configuration authority.
public struct DecodedCatalogSource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: SourceURLIdentity
    public let context: CatalogRequestContext
    public let expectedRevision: UInt64
    public let schemaVersion: UInt32
    public let payloadDigest: ByStoreDomain.SHA256Digest
    public let originalFeed: Data
    public let groupID: SourceGroupID?
    public let name: CatalogText
    public let subtitle: CatalogText?
    public let summary: CatalogText?
    public let icon: CatalogArtwork?
    public let header: CatalogArtwork?
    public let website: URL?
    public let authenticationHeritage: CatalogSourceAuthenticationHeritage?
    public var supportURL: URL? { authenticationHeritage?.supportURL }
    public let apps: [DecodedCatalogApp]
    public let news: [DecodedCatalogNews]
    public let featuredApps: [OriginalBundleID]?
    public let validation: SourceValidationReport

    public var description: String { "DecodedCatalogSource(schema: \(schemaVersion), content: <redacted>)" }
    public var debugDescription: String { description }
}

public struct DecodedCatalogApp: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bundleID: OriginalBundleID
    public let name: CatalogText
    public let developer: CatalogText?
    public let summary: CatalogText?
    public let subtitle: CatalogText?
    public let category: CatalogText?
    public let icon: CatalogArtwork
    public let screenshots: [DecodedCatalogScreenshot]
    public let entitlements: [CatalogPermission]
    public let privacy: [CatalogPermission]
    public let releases: [DecodedCatalogRelease]
    public let platformURLs: [DecodedCatalogPlatformURL]
    public let fallbackDownloadURL: URL?
    public let marketplaceID: CatalogText?
    public let pledge: CatalogPledgeMetadata?

    /// A platform list can describe other platforms without authorizing any installation.
    public var containsIOSMetadata: Bool {
        platformURLs.isEmpty || platformURLs.contains { $0.platform.rawValue == "ios" }
    }

    public var description: String { "DecodedCatalogApp(<redacted>)" }
    public var debugDescription: String { description }
}

public struct DecodedCatalogRelease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let track: ReleaseTrackID
    public let version: ReleaseVersion
    public let build: ReleaseBuild?
    public let date: Date
    public let notes: CatalogText?
    public let downloadURL: URL
    public let contentDigest: ArtifactContentDigest?
    public let descriptorDigest: ArtifactDescriptorDigest
    public let byteCount: UInt64
    public let operatingSystems: CatalogOSRange

    public var description: String { "DecodedCatalogRelease(<redacted>)" }
    public var debugDescription: String { description }
}

public struct DecodedCatalogPlatformURL: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let platform: ReleasePlatformID
    public let url: URL

    public var description: String { "DecodedCatalogPlatformURL(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CatalogScreenshotDevice: String, Hashable, Sendable {
    case iphone
    case ipad
}

public struct DecodedCatalogScreenshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let artwork: CatalogArtwork
    public let device: CatalogScreenshotDevice
    public let width: Int16?
    public let height: Int16?

    public var description: String { "DecodedCatalogScreenshot(<redacted>)" }
    public var debugDescription: String { description }
}

public struct DecodedCatalogNews: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let item: CatalogNewsItem
    public let appBundleID: OriginalBundleID?
    public let artwork: CatalogArtwork?
    public let requestsNotification: Bool

    public var description: String { "DecodedCatalogNews(<redacted>)" }
    public var debugDescription: String { description }
}

/// The scoped parse is pure. An original M09 owner still validates admission, identifies
/// catalog rows, and commits a revision through the existing writer.
public enum LegacyAndModernSourceFormats {
    public static func decode(_ data: Data, input: SourceInput, policy: FetchPolicy,
                              clock: any MonotonicClock) throws -> DecodedCatalogSource {
        let context = input.context
        try check(context, clock)
        guard context == policy.context, context.scope.appID == nil else { throw failure(.staleGeneration, context) }
        guard BoundedJSONMembers.accepts(data, maximumBytes: Int(policy.responseByteLimit),
            maximumArrayCount: OwnerMutationPlan.maximumMutations,
            maximumMembers: OwnerMutationPlan.maximumMutations * SourceApplication.maximumPermissions,
            allowsJSON5: true) else {
            throw failure(.invalidInput, context)
        }
        try check(context, clock)

        do {
            let identity = try SourceURLIdentity(normalizing: input.url)
            let decoder = JSONDecoder()
            decoder.allowsJSON5 = true
            let wire = try decoder.decode(SourceFormatWire.Document.self, from: data)
            var remainingRows = OwnerMutationPlan.maximumMutations - 1
            var apps: [DecodedCatalogApp] = []
            var bundleIDs = Set<OriginalBundleID>()
            for app in wire.apps {
                try check(context, clock)
                guard remainingRows > 0 else { throw SourceFormatWire.Rejection.invalid }
                let decoded = try app.project(remainingReleases: remainingRows - 1)
                guard bundleIDs.insert(decoded.bundleID).inserted else { throw SourceFormatWire.Rejection.duplicate }
                remainingRows -= decoded.releases.count + 1
                apps.append(decoded)
            }
            guard wire.news.count <= SourceApplication.maximumNewsItems else { throw SourceFormatWire.Rejection.invalid }
            let news = try wire.news.map { try $0.project() }
            guard Set(news.map(\.item.identifier)).count == news.count else { throw SourceFormatWire.Rejection.duplicate }
            var represented = Set<OriginalBundleID>()
            let featured = try wire.featuredApps?.compactMap { raw -> OriginalBundleID? in
                try check(context, clock)
                let id = try SourceFormatWire.bundleID(raw)
                return bundleIDs.contains(id) && represented.insert(id).inserted ? id : nil
            }
            let warnsAboutPlatform = apps.contains { app in
                app.platformURLs.contains { $0.platform.rawValue != "ios" }
            }
            let validation = try SourceValidationReport(issues: warnsAboutPlatform
                ? [SourceValidationIssue(code: .unsupportedPlatform, severity: .warning)] : [])
            let decoded = try DecodedCatalogSource(
                identity: identity, context: context, expectedRevision: policy.expectedRevision,
                schemaVersion: wire.version ?? 1, payloadDigest: digest(data), originalFeed: data,
                groupID: wire.identifier.map(SourceGroupID.init), name: CatalogText(wire.name),
                subtitle: SourceFormatWire.optionalText(wire.subtitle), summary: SourceFormatWire.optionalText(wire.summary),
                icon: wire.iconURL.map(SourceFormatWire.artwork), header: wire.headerURL.map(SourceFormatWire.artwork),
                website: wire.website.map(SourceFormatWire.link),
                authenticationHeritage: SourceAuthenticationAndPledgeHeritage.source(
                    supportURL: wire.patreonURL.map(SourceFormatWire.link), userInfo: wire.userInfo),
                apps: apps, news: news, featuredApps: featured, validation: validation
            )
            guard decoded.schemaVersion > 0 else { throw SourceFormatWire.Rejection.invalid }
            try check(context, clock)
            return decoded
        } catch SourceFormatWire.Rejection.duplicate {
            throw failure(.duplicateIdentity, context)
        } catch is DigestValidationError {
            throw failure(.integrityFailure, context)
        } catch let reason as Failure where reason.code == .deadlineExceeded || reason.code == .cancelled {
            throw reason
        } catch {
            try check(context, clock)
            throw failure(.invalidInput, context)
        }
    }

    static func digest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(CryptoKit.SHA256.hash(data: data)))
    }

    private static func check(_ context: CatalogRequestContext, _ clock: any MonotonicClock) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        if context.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, context) }
    }

    private static func failure(_ code: FailureCode, _ context: CatalogRequestContext) -> Failure {
        let cancelled = code == .cancelled
        let interrupted = cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: interrupted ? .cancellation : .application,
            code: code, phase: .validating, retry: interrupted ? .newAttempt : .never,
            effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: interrupted ? .startNewAttempt : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
