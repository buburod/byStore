@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// A pending source review derived from the app's source route. Parsing supplies an
/// immutable owner input, while the existing M09 writer still requires SourceConsent.
public struct DeepLinkSourceAddition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private static let route = "bystore://source"
    private static let maximumLinkBytes = 3 * SourceURLIdentity.maximumURLUTF8Count + "bystore://source/?%75%72%6C=".utf8.count

    public let input: SourceInput
    public let sourceIdentity: SourceURLIdentity

    public init(_ link: String, context: CatalogRequestContext) throws {
        guard link.utf8.count <= Self.maximumLinkBytes,
              let delimiter = link.firstIndex(of: "?") else { throw Self.invalid(context) }
        let route = link[..<delimiter].lowercased()
        guard route == Self.route || route == Self.route + "/",
              let components = URLComponents(string: link), components.string == link,
              components.fragment == nil,
              let query = components.queryItems, query.count == 1, query[0].name.lowercased() == "url",
              let decoded = query[0].value else { throw Self.invalid(context) }
        let address = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.utf8.count <= SourceURLIdentity.maximumURLUTF8Count,
              !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !address.contains("\\"), address.range(of: "%(?![0-9A-Fa-f]{2})", options: .regularExpression) == nil,
              let url = URL(string: address) else { throw Self.invalid(context) }
        do {
            sourceIdentity = try SourceURLIdentity(normalizing: url)
        } catch {
            throw Self.invalid(context)
        }
        input = SourceInput(url: url, context: context)
    }

    /// The catalog owner rechecks current scope, configuration, discovery restrictions
    /// and revisions when the source review is requested.
    @_spi(PrivateStore)
    public func prepareReview(using owner: SourceAddValidation, policy: FetchPolicy) async throws -> ValidatedSourceAddition {
        try await owner.preview(input, policy: policy)
    }

    public var description: String { "DeepLinkSourceAddition(<redacted>)" }
    public var debugDescription: String { description }

    private static func invalid(_ context: CatalogRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: .invalidInput, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
