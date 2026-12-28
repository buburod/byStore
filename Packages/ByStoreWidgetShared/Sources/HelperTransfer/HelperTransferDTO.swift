import Foundation

extension HelperTransferDTO {
    public static let version: UInt16 = 1
    public static let maximumMessageBytes = 8_192
    public static let maximumManifestBytes: UInt64 = 64 * 1_024 * 1_024

    public enum WireError: Error, Equatable, Sendable {
        case malformed
        case tooLarge
        case unsupportedVersion
        case wrongScope
        case expired
        case replayed
        case unavailable
        case cancelled
    }

    /// The current owner supplies the digest of the frozen scope and generations.
    /// Neither the digest nor any identity decoded from the wire grants access.
    public struct Binding: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let installationID: UUID
        public let scopeDigest: String
        public let helperBundleID: String
        public let helperVersion: String
        public let transferGroupID: String
        public let transferRootID: UUID
        public let operationID: UUID
        public let attemptID: UUID
        public let nonce: UUID
        public let expiresAtMilliseconds: UInt64

        public init(
            installationID: UUID, scopeDigest: String, helperBundleID: String, helperVersion: String,
            transferGroupID: String, transferRootID: UUID, operationID: UUID, attemptID: UUID,
            nonce: UUID, expiresAtMilliseconds: UInt64
        ) {
            self.installationID = installationID
            self.scopeDigest = scopeDigest
            self.helperBundleID = helperBundleID
            self.helperVersion = helperVersion
            self.transferGroupID = transferGroupID
            self.transferRootID = transferRootID
            self.operationID = operationID
            self.attemptID = attemptID
            self.nonce = nonce
            self.expiresAtMilliseconds = expiresAtMilliseconds
        }

        fileprivate func validate() throws {
            guard isDigest(scopeDigest), isIdentifier(helperBundleID),
                  !helperVersion.isEmpty, helperVersion.utf8.count <= 128,
                  helperVersion.utf8.allSatisfy(identifierByte),
                  transferGroupID.hasPrefix("group."), isIdentifier(transferGroupID),
                  expiresAtMilliseconds > 0 else { throw WireError.malformed }
        }

        public var description: String { "HelperTransfer.Binding(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Action: String, Codable, Sendable {
        case backup
        case restore
    }

    public struct Request: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let version: UInt16
        public let binding: Binding
        public let action: Action
        public let backupRecordID: UUID

        public init(binding: Binding, action: Action, backupRecordID: UUID) {
            self.version = HelperTransferDTO.version
            self.binding = binding
            self.action = action
            self.backupRecordID = backupRecordID
        }

        public var description: String { "HelperTransfer.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// An integrity observation for the expected transfer root. It contains no file name or destination.
    public struct ManifestReceipt: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let schemaVersion: UInt16
        public let backupRecordID: UUID
        public let digest: String
        public let byteCount: UInt64

        public init(backupRecordID: UUID, digest: String, byteCount: UInt64) throws {
            self.schemaVersion = 1
            self.backupRecordID = backupRecordID
            self.digest = digest
            self.byteCount = byteCount
            try validate()
        }

        fileprivate func validate() throws {
            guard schemaVersion == 1 else { throw WireError.unsupportedVersion }
            guard isDigest(digest), byteCount > 0, byteCount <= maximumManifestBytes else { throw WireError.malformed }
        }

        public var description: String { "HelperTransfer.ManifestReceipt(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Callback: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let version: UInt16
        public let binding: Binding
        public let callbackID: UUID
        public let manifest: ManifestReceipt

        public init(binding: Binding, callbackID: UUID, manifest: ManifestReceipt) {
            self.version = HelperTransferDTO.version
            self.binding = binding
            self.callbackID = callbackID
            self.manifest = manifest
        }

        public var description: String { "HelperTransfer.Callback(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static func encode(_ request: Request) throws -> Data {
        guard request.version == version else { throw WireError.unsupportedVersion }
        try request.binding.validate()
        return try canonicalBytes(request)
    }

    public static func encode(_ callback: Callback) throws -> Data {
        guard callback.version == version else { throw WireError.unsupportedVersion }
        try callback.binding.validate()
        try callback.manifest.validate()
        return try canonicalBytes(callback)
    }

    public static func decodeRequest(_ bytes: Data) throws -> Request {
        let request = try decode(Request.self, bytes)
        guard try encode(request) == bytes else { throw WireError.malformed }
        return request
    }

    public static func decodeCallback(_ bytes: Data) throws -> Callback {
        let callback = try decode(Callback.self, bytes)
        guard try encode(callback) == bytes else { throw WireError.malformed }
        return callback
    }

    /// Canonical v1 uses UTF-8 JSON with sorted fields. Comparing the complete encoding
    /// rejects unknown and duplicate fields, alternate representations and trailing bytes.
    private static func canonicalBytes(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(value) else { throw WireError.malformed }
        guard bytes.count <= maximumMessageBytes else { throw WireError.tooLarge }
        return bytes
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, _ bytes: Data) throws -> Value {
        guard bytes.count <= maximumMessageBytes else { throw WireError.tooLarge }
        guard let value = try? JSONDecoder().decode(type, from: bytes) else { throw WireError.malformed }
        return value
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value.utf8.allSatisfy(identifierByte)
            && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }

    private static func identifierByte(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) || value == 45 || value == 46
    }
}
