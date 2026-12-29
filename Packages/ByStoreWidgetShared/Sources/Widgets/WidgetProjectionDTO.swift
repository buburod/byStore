import CryptoKit
import Darwin
import Foundation
import ImageIO

public enum WidgetWireError: Error, Equatable, Sendable {
    case malformed
    case unsupportedVersion
    case tooLarge
    case expired
    case missing
}

/// P20 is intentionally independent of private Domain identities. The app supplies opaque
/// presentation IDs and selects the public fields before crossing the App Group boundary.
extension WidgetProjectionDTO {
    public struct Snapshot: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public static let currentVersion: UInt16 = 2
        public static let maximumApplications = 256
        public static let maximumSnapshotBytes = 512 * 1_024
        public static let maximumIconBytes = 8 * 1_024 * 1_024
        public static let maximumAge: TimeInterval = 7 * 24 * 60 * 60

        public enum Activity: String, Codable, Sendable { case active, inactive, expired, unknown }
        public enum Condition: String, Codable, Sendable { case current, partial, unknown, unavailable }
        public enum Issue: String, Codable, Sendable {
            case applicationExpired, updateCheckUnavailable, refreshUnavailable, operationNeedsAttention
            case operationOutcomeUnknown, snapshotStale, setupRequired
        }

        public struct Icon: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
            public let digest: String
            public let pixelWidth: UInt16
            public let pixelHeight: UInt16

            public init(digest: String, pixelWidth: UInt16, pixelHeight: UInt16) throws {
                self.digest = digest
                self.pixelWidth = pixelWidth
                self.pixelHeight = pixelHeight
                try validate()
            }

            fileprivate func validate() throws {
                guard digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      (1...1_024).contains(pixelWidth), (1...1_024).contains(pixelHeight) else {
                    throw WidgetWireError.malformed
                }
            }

            public var description: String { "WidgetProjectionDTO.Icon(<redacted>)" }
            public var debugDescription: String { description }
        }

        public struct Application: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
            public let id: UUID
            public let displayName: String
            public let activity: Activity
            public let expirationDate: Date?
            public let icon: Icon?

            public init(id: UUID, displayName: String, activity: Activity, expirationDate: Date? = nil, icon: Icon? = nil) throws {
                self.id = id
                self.displayName = displayName
                self.activity = activity
                self.expirationDate = expirationDate
                self.icon = icon
                try validate()
            }

            fileprivate func validate() throws {
                guard WidgetWireCodec.isOpaqueID(id), !displayName.isEmpty, displayName.utf8.count <= 160,
                      !displayName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      expirationDate?.timeIntervalSince1970.isFinite ?? true else {
                    throw WidgetWireError.malformed
                }
                try icon?.validate()
            }

            public var description: String { "WidgetProjectionDTO.Application(<redacted>)" }
            public var debugDescription: String { description }
        }

        public enum Read: Equatable, Sendable {
            case current(Snapshot)
            case stale(Snapshot)
            case unavailable(WidgetWireError)
        }

        private struct Wire: Codable {
            let version: UInt16
            let revision: UInt64
            let lastUpdated: Date
            let expiresAt: Date
            let applications: [Application]
            let condition: Condition?
            let issues: [Issue]?
            let supportedActions: [WidgetActionDTO.Kind]?
        }

        public let version: UInt16
        public let revision: UInt64
        public let lastUpdated: Date
        public let expiresAt: Date
        public let applications: [Application]
        public let condition: Condition
        public let issues: [Issue]
        public let supportedActions: Set<WidgetActionDTO.Kind>

        public init(revision: UInt64, lastUpdated: Date, expiresAt: Date, applications: [Application],
                    condition: Condition = .current, issues: [Issue] = [], supportedActions: Set<WidgetActionDTO.Kind> = []) throws {
            try self.init(Wire(version: Self.currentVersion, revision: revision, lastUpdated: lastUpdated, expiresAt: expiresAt,
                applications: applications, condition: condition, issues: issues,
                supportedActions: supportedActions.sorted { $0.rawValue < $1.rawValue }))
        }

        private init(_ wire: Wire) throws {
            guard wire.revision > 0, wire.lastUpdated.timeIntervalSince1970.isFinite,
                  wire.expiresAt.timeIntervalSince1970.isFinite, wire.expiresAt > wire.lastUpdated,
                  wire.expiresAt.timeIntervalSince(wire.lastUpdated) <= Self.maximumAge,
                  wire.applications.count <= Self.maximumApplications,
                  Set(wire.applications.map(\.id)).count == wire.applications.count else {
                throw WidgetWireError.malformed
            }
            let condition: Condition
            let issues: [Issue]
            let actions: [WidgetActionDTO.Kind]
            switch wire.version {
            case 1:
                guard wire.condition == nil, wire.issues == nil, wire.supportedActions == nil else {
                    throw WidgetWireError.malformed
                }
                condition = .current
                issues = []
                actions = []
            case Self.currentVersion:
                guard let suppliedCondition = wire.condition, let suppliedIssues = wire.issues,
                      let suppliedActions = wire.supportedActions,
                      suppliedIssues.count <= 16, Set(suppliedIssues).count == suppliedIssues.count,
                      Set(suppliedActions).count == suppliedActions.count else { throw WidgetWireError.malformed }
                condition = suppliedCondition
                issues = suppliedIssues
                actions = suppliedActions
            default:
                throw WidgetWireError.unsupportedVersion
            }
            guard condition != .unavailable || (wire.applications.isEmpty && actions.isEmpty),
                  !actions.contains(.openApplication) || !wire.applications.isEmpty else { throw WidgetWireError.malformed }
            for application in wire.applications { try application.validate() }
            self.version = wire.version
            self.revision = wire.revision
            self.lastUpdated = wire.lastUpdated
            self.expiresAt = wire.expiresAt
            self.applications = wire.applications
            self.condition = condition
            self.issues = issues
            self.supportedActions = Set(actions)
        }

        public func encode() throws -> Data {
            guard version == Self.currentVersion else { throw WidgetWireError.unsupportedVersion }
            return try WidgetWireCodec.encode(Wire(version: version, revision: revision,
                lastUpdated: lastUpdated, expiresAt: expiresAt, applications: applications,
                condition: condition, issues: issues, supportedActions: supportedActions.sorted { $0.rawValue < $1.rawValue }),
                limit: Self.maximumSnapshotBytes)
        }

        public static func decode(_ data: Data) throws -> Self {
            let version = try WidgetWireCodec.version(of: data, limit: maximumSnapshotBytes)
            guard version == 1 || version == currentVersion else { throw WidgetWireError.unsupportedVersion }
            let wire = try WidgetWireCodec.decode(Wire.self, data)
            let projection = try Self(wire)
            // The wire admits exactly the canonical field set, including nested rows and icons.
            // This also rejects duplicate keys, alternate encodings and trailing bytes.
            let canonical = version == 1 ? try WidgetWireCodec.encode(wire, limit: maximumSnapshotBytes) : try projection.encode()
            guard canonical == data else { throw WidgetWireError.malformed }
            return projection
        }

        public static func read(in appGroupRoot: URL, at now: Date) -> Read {
            do {
                let bytes = try readFile("snapshot.json", in: appGroupRoot, limit: maximumSnapshotBytes)
                let snapshot = try decode(bytes)
                guard now.timeIntervalSince1970.isFinite, now >= snapshot.lastUpdated else {
                    return .unavailable(.malformed)
                }
                return now < snapshot.expiresAt ? .current(snapshot) : .stale(snapshot)
            } catch let error as WidgetWireError {
                return .unavailable(error)
            } catch {
                return .unavailable(.malformed)
            }
        }

        /// Missing or invalid icons use the caller's placeholder. Digests bind the asset across a
        /// concurrent generation change, even if the previous directory has already been retired.
        public static func readIcon(_ icon: Icon, in appGroupRoot: URL) -> Data? {
            guard (try? icon.validate()) != nil,
                  let data = try? readFile(icon.digest + ".png", in: appGroupRoot, limit: maximumIconBytes),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == icon.digest,
                  let image = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(image) as String? == "public.png", CGImageSourceGetCount(image) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any],
                  (properties[kCGImagePropertyPixelWidth as String] as? Int) == Int(icon.pixelWidth),
                  (properties[kCGImagePropertyPixelHeight as String] as? Int) == Int(icon.pixelHeight),
                  CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else { return nil }
            return data
        }

        private static func readFile(_ name: String, in root: URL, limit: Int) throws -> Data {
            // M01 supplies the OS-resolved, dedicated widget-group root. File names never come from
            // private input or a path in the projection. Open the directory once to pin this generation.
            guard root.isFileURL, root.path.hasPrefix("/"), !root.path.contains("\0") else { throw WidgetWireError.malformed }
            let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw WidgetWireError.missing }
            defer { _ = Darwin.close(directory) }
            let generation = openat(directory, "current", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard generation >= 0 else { throw WidgetWireError.missing }
            defer { _ = Darwin.close(generation) }
            let file = openat(generation, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { throw WidgetWireError.missing }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            var info = stat()
            guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0 else { throw WidgetWireError.malformed }
            guard info.st_size <= limit else { throw WidgetWireError.tooLarge }
            guard let data = try? handle.read(upToCount: limit + 1), data.count == info.st_size else {
                throw WidgetWireError.malformed
            }
            return data
        }

        public var description: String { "WidgetProjectionDTO(<redacted>)" }
        public var debugDescription: String { description }
    }
}
