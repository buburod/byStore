import Foundation

/// Version metadata observed from the exact archive represented by the manifest.
/// These fields describe the bundle and carry no signing or installation authority.
public struct BundleMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let manifest: BundleManifest
    public let version: ReleaseVersion
    public let build: ReleaseBuild

    public init(manifest: BundleManifest, version: ReleaseVersion, build: ReleaseBuild) throws {
        for value in [version.rawValue, build.rawValue] {
            guard (1...128).contains(value.utf8.count),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ArtifactContractFailure.invalid()
            }
        }
        self.manifest = manifest
        self.version = version
        self.build = build
    }

    public var description: String { "BundleMetadata(<redacted>)" }
    public var debugDescription: String { description }
}
