import Foundation

/// An entry in the public discovery feed. Its identifier is feed metadata, never a SourceID.
public struct SourceDiscoveryEntry: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identifier: String
    public let sourceURL: URL?
    public let bundleIDs: [String]?
    fileprivate let identity: SourceURLIdentity?

    public init(identifier: String, sourceURL: URL? = nil, bundleIDs: [String]? = nil) throws {
        guard Self.validIdentifier(identifier),
              bundleIDs.map({ ids in
                  ids.count <= SettingValue.maximumListCount && Set(ids).count == ids.count
                      && ids.allSatisfy(Self.validIdentifier)
              }) ?? true else {
            throw SourceDiscoveryValidationFailure.invalidEntry
        }
        self.identifier = identifier
        self.sourceURL = sourceURL
        self.bundleIDs = bundleIDs
        identity = try sourceURL.map(SourceURLIdentity.init(normalizing:))
    }

    private enum CodingKeys: String, CodingKey { case identifier, sourceURL, bundleIDs }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            identifier: fields.decode(String.self, forKey: .identifier),
            sourceURL: fields.decodeIfPresent(URL.self, forKey: .sourceURL),
            bundleIDs: decodeDiscoveryList(String.self, from: fields, forKey: .bundleIDs, limit: SettingValue.maximumListCount)
        )
    }

    fileprivate var retainedStrings: [String] {
        [identifier] + (sourceURL.map { [$0.absoluteString] } ?? []) + (bundleIDs ?? [])
    }

    private static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= SettingValue.maximumStringBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public var description: String { "SourceDiscoveryEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SourceDiscoveryValidationFailure: String, Error, Sendable {
    case invalidEntry
    case duplicateEntry
    case resourceLimit
}

/// One complete observation of the known-source feed. Feed ordering is presentation ordering.
public struct SourceDiscoveryFeed: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let version: Int
    public let recommended: [SourceDiscoveryEntry]
    public let blocked: [SourceDiscoveryEntry]

    public var defaultSourceIDs: [String] { recommended.map(\.identifier) }

    public init(version: Int, recommended: [SourceDiscoveryEntry], blocked: [SourceDiscoveryEntry]) throws {
        guard recommended.count <= SettingValue.maximumListCount, blocked.count <= OwnerMutationPlan.maximumMutations else {
            throw SourceDiscoveryValidationFailure.resourceLimit
        }
        for entries in [recommended, blocked] {
            let identities = entries.compactMap { $0.identity?.normalizedURL }
            guard Set(entries.map(\.identifier)).count == entries.count, Set(identities).count == identities.count else {
                throw SourceDiscoveryValidationFailure.duplicateEntry
            }
        }
        var retainedBytes: UInt64 = 0
        for entry in recommended + blocked {
            for string in entry.retainedStrings {
                let (next, overflow) = retainedBytes.addingReportingOverflow(UInt64(string.utf8.count))
                guard !overflow, next <= FetchPolicy.maximumResponseBytes else {
                    throw SourceDiscoveryValidationFailure.resourceLimit
                }
                retainedBytes = next
            }
        }
        self.version = version
        self.recommended = recommended
        self.blocked = blocked
    }

    private enum CodingKeys: String, CodingKey { case version, recommended = "default", blocked }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            version: fields.decode(Int.self, forKey: .version),
            recommended: decodeDiscoveryList(SourceDiscoveryEntry.self, from: fields, forKey: .recommended,
                                              limit: SettingValue.maximumListCount) ?? [],
            blocked: decodeDiscoveryList(SourceDiscoveryEntry.self, from: fields, forKey: .blocked,
                                          limit: OwnerMutationPlan.maximumMutations) ?? []
        )
    }

    /// Entries without a source URL still participate in SET-077, but cannot start previews.
    public var availableRecommendations: [SourceDiscoveryEntry] {
        recommended.filter { entry in
            guard let identity = entry.identity else { return false }
            return !blocks(identity)
        }
    }

    public func blocks(_ candidate: SourceCandidate) -> Bool {
        blocks(candidate.requestIdentity) || blocks(candidate.finalIdentity)
            || candidate.redirects.contains { blocks($0.to) }
    }

    public func blocks(_ identity: SourceURLIdentity) -> Bool {
        let rawURL = identity.normalizedURL.rawValue
        let legacyKey = Self.historicalDenialKey(rawURL)
        return blocked.contains { entry in
            if let exact = entry.identity {
                return exact.normalizedURL == identity.normalizedURL
            }
            return entry.identifier == rawURL || entry.identifier == legacyKey
        }
    }

    /// Historical URL-shaped IDs without a sourceURL can express a denial. This key is
    /// never substituted for a canonical URL identity or used to admit or merge sources.
    private static func historicalDenialKey(_ rawURL: String) -> String? {
        guard let parts = URLComponents(string: rawURL), let host = parts.host else { return nil }
        let name = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let port = parts.port.flatMap { [80, 443].contains($0) ? nil : ":\($0)" } ?? ""
        let path = parts.path.replacingOccurrences(of: "//", with: "/")
        let untrailed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return (name + port + untrailed).lowercased()
    }

    public var description: String { "SourceDiscoveryFeed(version: \(version), contents: <redacted>)" }
    public var debugDescription: String { description }
}

/// The installation's current registry observation and its writer revision. No observation
/// means SET-077 is absent. A successfully observed empty list remains explicitly empty.
public struct SourceDiscoverySnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let revision: StoreRevision
    public let feed: SourceDiscoveryFeed?
    public var defaultSourceIDs: [String]? { feed?.defaultSourceIDs }

    public init(revision: StoreRevision, feed: SourceDiscoveryFeed?) {
        self.revision = revision
        self.feed = feed
    }

    public var description: String { "SourceDiscoverySnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read the anonymous discovery feed with the frozen M02 cache policy and caller deadline.
/// Implementations must bound the response before materializing the body and validate HTTP status.
public protocol SourceDiscoveryReader: Sendable {
    func readDiscoveryFeed(bypassingCache: Bool, deadline: MonotonicDeadline) async throws -> Data
}

/// Only the M09 repository may install a new observation using the existing M17 writer CAS.
public protocol SourceDiscoveryStore: Sendable {
    func discoverySnapshot(for scope: Scope, before deadline: MonotonicDeadline) async throws -> SourceDiscoverySnapshot
    func commitDiscovery(_ feed: SourceDiscoveryFeed, replacing revision: StoreRevision,
                         context: CatalogRequestContext, batchID: UUID) async throws -> CommitReceipt
}

private func decodeDiscoveryList<T: Decodable, Key: CodingKey>(
    _ type: T.Type, from fields: KeyedDecodingContainer<Key>, forKey key: Key, limit: Int
) throws -> [T]? {
    guard fields.contains(key), try !fields.decodeNil(forKey: key) else { return nil }
    var list = try fields.nestedUnkeyedContainer(forKey: key)
    if let count = list.count, count > limit { throw SourceDiscoveryValidationFailure.resourceLimit }
    var result: [T] = []
    while !list.isAtEnd {
        guard result.count < limit else { throw SourceDiscoveryValidationFailure.resourceLimit }
        result.append(try list.decode(type))
    }
    return result
}
