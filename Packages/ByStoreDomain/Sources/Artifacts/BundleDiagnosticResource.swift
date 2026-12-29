import Foundation

/// A selector for one resource in the protected original, relative to its verified manifest.
public struct BundleDiagnosticSelection: Hashable, Sendable, CustomDebugStringConvertible {
    public enum Resource: Hashable, Sendable, CustomDebugStringConvertible {
        case information
        case entitlements
        case codeResources
        case executable
        case preview(BundleRelativePath)

        public var debugDescription: String { "BundleDiagnosticSelection.Resource(<redacted>)" }
    }

    /// nil selects the verified main application.
    public let target: BundleRelativePath?
    public let resource: Resource

    public init(target: BundleRelativePath? = nil, resource: Resource) {
        self.target = target
        self.resource = resource
    }

    public var debugDescription: String { "BundleDiagnosticSelection(<redacted>)" }
}

public struct BundleDiagnosticBinding: Hashable, Sendable, CustomDebugStringConvertible {
    public let lease: ArtifactLease
    public let manifestID: ManifestID
    public let selection: BundleDiagnosticSelection

    public init(lease: ArtifactLease, manifestID: ManifestID, selection: BundleDiagnosticSelection) {
        self.lease = lease
        self.manifestID = manifestID
        self.selection = selection
    }

    public var debugDescription: String { "BundleDiagnosticBinding(<redacted>)" }
}

/// Only the scalar and structured diagnostic display projection can be released for copying.
public struct BundleDiagnosticField: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Release: Hashable, Sendable {
        case publicDiagnostic
        case privateValue
        case protectedValue
        case unclassified
    }

    public enum Value: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case text(String)
        case integer(Int64)
        case flag(Bool)
        case list([BundleDiagnosticField])
        case dictionary([BundleDiagnosticField])
        case withheld

        public var description: String { "BundleDiagnosticField.Value(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let binding: BundleDiagnosticBinding
    public let key: String
    public let release: Release
    public let value: Value

    public init(binding: BundleDiagnosticBinding, key: String, release: Release, value: Value) {
        self.binding = binding
        self.key = key
        self.release = release
        self.value = value
    }

    public var description: String { "BundleDiagnosticField(<redacted>)" }
    public var debugDescription: String { description }
}

public struct BundleDiagnosticPreview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Format: Sendable {
        case png, jpeg, pdf
    }

    public let binding: BundleDiagnosticBinding
    public let format: Format
    private let bytes: Data

    public init(binding: BundleDiagnosticBinding, format: Format, bytes: Data) {
        self.binding = binding
        self.format = format
        self.bytes = bytes
    }

    @_spi(BundleDiagnosticPreview)
    public func withBytes<Result>(_ use: (Format, UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try bytes.withUnsafeBytes { try use(format, $0) }
    }

    public var description: String { "BundleDiagnosticPreview(<redacted>)" }
    public var debugDescription: String { description }
}

public struct BundleDiagnosticReading: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let binding: BundleDiagnosticBinding
    public let fields: [BundleDiagnosticField]
    public let preview: BundleDiagnosticPreview?

    public init(binding: BundleDiagnosticBinding, fields: [BundleDiagnosticField], preview: BundleDiagnosticPreview? = nil) {
        self.binding = binding
        self.fields = fields
        self.preview = preview
    }

    public var description: String { "BundleDiagnosticReading(<redacted>)" }
    public var debugDescription: String { description }
}
