/// The observed PNG content bound to the exact icon source and private stage.
public struct BundleIconRendering: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let source: ArtifactRef
    public let stage: StageLease
    public let digest: SHA256Digest
    public let scale: UInt8

    @_spi(BoundedInput)
    public init(source: ArtifactRef, stage: StageLease, digest: SHA256Digest, scale: UInt8) {
        self.source = source
        self.stage = stage
        self.digest = digest
        self.scale = scale
    }

    public var description: String { "BundleIconRendering(<redacted>)" }
    public var debugDescription: String { description }
}
