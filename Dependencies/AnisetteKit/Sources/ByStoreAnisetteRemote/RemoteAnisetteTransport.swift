import ByStoreDomain
import Foundation

/// A provider-scoped read. The legacy form carries no stored provider material.
public enum RemoteHeaderQuery: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case legacy
    case providerState(scope: ProviderScope, identifier: Data, state: Data)

    public var description: String { "RemoteHeaderQuery(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RemoteHeaderReply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Preserve duplicate entries so the client can reject a conflicting response.
    case fields([AnisetteHeaders.Entry])
    case unsupportedVersion
    case rejected

    public var description: String { "RemoteHeaderReply(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RemoteProvisioningMessage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case requestIdentifier
    case requestStart
    case challenge(Data)
    case completed(Data)
    case rejected

    public var description: String { "RemoteProvisioningMessage(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RemoteProvisioningReply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case identifier(Data)
    case start(Data)
    case finish(RemoteProvisioningConfirmation)

    public var description: String { "RemoteProvisioningReply(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque confirmation supplied by the existing issuer boundary for this attempt.
public struct RemoteProvisioningConfirmation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let message: Data
    public let token: Data

    public init(message: Data, token: Data) {
        self.message = message
        self.token = token
    }

    public var description: String { "RemoteProvisioningConfirmation(<redacted>)" }
    public var debugDescription: String { description }
}

/// One transport-owned connection for the frozen operation. The transport must
/// retain its cleanup authority if closing fails and accept cleanup on cancellation.
public protocol RemoteProvisioningConnection: Sendable {
    var operation: OperationIdentity { get }
    func receive(deadline: MonotonicDeadline) async throws -> RemoteProvisioningMessage
    func send(_ reply: RemoteProvisioningReply, deadline: MonotonicDeadline) async throws
    func close() async throws
}

/// M04 supplies the authorized peer transport. It enforces TLS, the exact
/// configured peer, bounded decoding before allocation, and cancellation and
/// deadline at dispatch. The request identity is local context for that fence.
/// M04 admits at most one provisioning attempt per provider state key and keeps
/// the exact operation reserved until an ambiguous open or completion is reconciled.
public protocol RemoteAnisetteTransport: Sendable {
    func readHeaders(
        _ query: RemoteHeaderQuery, endpoint: ProviderEndpoint, request: AnisetteRequest, deadline: MonotonicDeadline
    ) async throws -> RemoteHeaderReply

    func openProvisioning(
        endpoint: ProviderEndpoint, request: AnisetteRequest, deadline: MonotonicDeadline
    ) async throws -> any RemoteProvisioningConnection
}
