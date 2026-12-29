import Foundation

/// A widget can request navigation. The app owns replay checking, scope resolution and
/// authorization from private truth when it consumes this independent wire envelope.
public struct WidgetActionDTO: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentVersion: UInt16 = 2
    public static let maximumBytes = 1_024

    public enum Kind: String, Codable, Sendable {
        case openApplication, openActiveApplications, openUpdates, openRefreshConfirmation
    }

    private struct Wire: Equatable, Codable, Sendable {
        let version: UInt16
        let nonce: UUID
        let kind: Kind
        let selectedApplication: UUID?
        let expiresAt: Date
    }

    private let wire: Wire

    public var version: UInt16 { wire.version }
    public var nonce: UUID { wire.nonce }
    public var kind: Kind { wire.kind }
    public var selectedApplication: UUID? { wire.selectedApplication }
    public var expiresAt: Date { wire.expiresAt }

    public init(nonce: UUID, kind: Kind, selectedApplication: UUID? = nil, expiresAt: Date) throws {
        try self.init(Wire(version: Self.currentVersion, nonce: nonce, kind: kind,
            selectedApplication: selectedApplication, expiresAt: expiresAt))
    }

    private init(_ wire: Wire) throws {
        guard WidgetWireCodec.isOpaqueID(wire.nonce),
              (wire.kind == .openApplication) == (wire.selectedApplication != nil),
              wire.selectedApplication.map(WidgetWireCodec.isOpaqueID) ?? true,
              wire.expiresAt.timeIntervalSince1970.isFinite else { throw WidgetWireError.malformed }
        self.wire = wire
    }

    public func encode() throws -> Data {
        guard version == Self.currentVersion else { throw WidgetWireError.unsupportedVersion }
        return try WidgetWireCodec.encode(wire, limit: Self.maximumBytes)
    }

    public static func decode(_ data: Data, at now: Date) throws -> Self {
        let version = try WidgetWireCodec.version(of: data, limit: maximumBytes)
        guard version == 1 || version == currentVersion else { throw WidgetWireError.unsupportedVersion }
        let wire = try WidgetWireCodec.decode(Wire.self, data)
        guard try WidgetWireCodec.encode(wire, limit: maximumBytes) == data,
              now.timeIntervalSince1970.isFinite else { throw WidgetWireError.malformed }
        let value = try Self(wire)
        guard now < value.expiresAt else { throw WidgetWireError.expired }
        guard value.expiresAt.timeIntervalSince(now) <= WidgetProjectionDTO.Snapshot.maximumAge else {
            throw WidgetWireError.malformed
        }
        return value
    }

    public var description: String { "WidgetActionDTO(<redacted>)" }
    public var debugDescription: String { description }
}

enum WidgetWireCodec {
    private struct Header: Decodable { let version: UInt16 }

    static func version(of data: Data, limit: Int) throws -> UInt16 {
        guard data.count <= limit else { throw WidgetWireError.tooLarge }
        return try decode(Header.self, data).version
    }

    static func encode(_ value: some Encodable, limit: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(value) else { throw WidgetWireError.malformed }
        guard data.count <= limit else { throw WidgetWireError.tooLarge }
        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let value = try? decoder.decode(type, from: data) else { throw WidgetWireError.malformed }
        return value
    }

    static func isOpaqueID(_ id: UUID) -> Bool {
        id != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}
