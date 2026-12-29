@_spi(BundleDiagnosticPreview) import ByStoreDomain
import Foundation

/// M18 inspection and release of a scoped M08 bundle observation.
public struct BundleResourceInspection: Sendable {
    public struct Authority: Sendable, CustomDebugStringConvertible {
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision

        public init(scope: Scope, generations: ContextGenerations, configurationRevision: ConfigurationRevision) {
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
        }

        public var debugDescription: String { "BundleResourceInspection.Authority(<redacted>)" }
    }

    public struct Report: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let reading: BundleDiagnosticReading
        fileprivate let context: FrozenContext

        public var fields: [BundleDiagnosticField] { reading.fields }
        public var canPreview: Bool { reading.preview != nil }
        public var description: String { "BundleResourceInspection.Report(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum CopySelection: Sendable, CustomDebugStringConvertible {
        case field([String])
        case displayProjection

        public var debugDescription: String { "BundleResourceInspection.CopySelection(<redacted>)" }
    }

    public enum CopyFormat: Sendable {
        case text, xml, json
    }

    public typealias Current = @Sendable (Scope) async throws -> Authority
    public typealias Read = @Sendable (OriginalPayloadLease, BundleDiagnosticSelection, ArchivePolicy) async throws
        -> BundleDiagnosticReading

    private let originals: any OriginalPayloadOwnerPort
    private let current: Current
    private let read: Read
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(originals: any OriginalPayloadOwnerPort, current: @escaping Current, read: @escaping Read,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.originals = originals
        self.current = current
        self.read = read
        self.clock = clock
        self.wallClock = wallClock
    }

    public func inspect(_ input: ArtifactLease, context: FrozenContext,
                        selection: BundleDiagnosticSelection, policy: ArchivePolicy) async throws -> Report {
        try await admit(input, context)
        let request = try OriginalPayloadRequest(artifactID: input.artifact.id, byteCount: input.artifact.byteCount,
            operation: input.operation, scope: input.scope, generations: input.generations, deadline: input.deadline)
        guard let original = try await ownerRead(input, { try await originals.retainOriginal(request) }) else {
            throw failure(.unavailable, input)
        }
        // Release only a hold that belongs to this task and artifact request.
        try original.validateBinding(for: request)
        let reading: BundleDiagnosticReading
        do {
            try await admit(input, context)
            try original.validate(for: request, at: clock.now())
            guard original.lease.artifact == input.artifact else { throw failure(.staleGeneration, input) }
            reading = try await read(original, selection, policy)
            guard reading.binding.lease == original.lease, reading.binding.selection == selection,
                  input.artifact.manifestID.map({ $0 == reading.binding.manifestID }) ?? true,
                  reading.preview.map({ $0.binding == reading.binding }) ?? true else {
                throw failure(.staleGeneration, input)
            }
        } catch {
            await originals.releaseOriginal(original)
            if let error = error as? Failure { throw error }
            throw failure(error is CancellationError ? .cancelled : .unavailable, input)
        }
        await originals.releaseOriginal(original)
        try await admit(reading.binding.lease, context)
        return Report(reading: reading, context: context)
    }

    public func copy(_ report: Report, selection: CopySelection, format: CopyFormat) async throws -> Data {
        let binding = report.reading.binding
        try await admit(binding.lease, report.context)
        guard !report.canPreview else { throw failure(.userRejected, binding.lease) }
        var release = BundleDiagnosticRelease(binding: binding)
        let value: Any
        switch selection {
        case .field(let path):
            guard !path.isEmpty else { return Data() }
            value = try release.field(path[...], in: report.fields)
        case .displayProjection:
            guard !report.fields.isEmpty else { return Data() }
            value = try release.object(report.fields, depth: 0)
        }

        let bytes: Data
        switch format {
        case .text:
            if let scalar = value as? String {
                bytes = Data(scalar.utf8)
            } else {
                bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted, .fragmentsAllowed])
            }
        case .xml:
            bytes = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        case .json:
            bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        }
        guard UInt64(bytes.count) <= DiagnosticExport.maximumByteCount else {
            throw failure(.invalidInput, binding.lease)
        }
        try check(binding.lease, report.context)
        return bytes
    }

    public func withPreview<Result: Sendable>(
        _ report: Report, using show: @Sendable (BundleDiagnosticPreview.Format, UnsafeRawBufferPointer) throws -> Result
    ) async throws -> Result {
        let input = report.reading.binding.lease
        try await admit(input, report.context)
        guard let preview = report.reading.preview else { throw failure(.unavailable, input) }
        let result = try preview.withBytes { format, bytes in
            guard (1...Int(ArchivePolicy.maximumStreamingBufferBytes)).contains(bytes.count) else {
                throw failure(.invalidInput, input)
            }
            return try show(format, bytes)
        }
        try check(input, report.context)
        return result
    }

    private func admit(_ lease: ArtifactLease, _ context: FrozenContext) async throws {
        try check(lease, context)
        let live = try await ownerRead(lease) { try await current(context.scope) }
        try check(lease, context)
        guard live.scope == context.scope, live.generations == context.generations,
              live.configurationRevision == context.configurationRevision else { throw failure(.staleGeneration, lease) }
    }

    private func ownerRead<Result: Sendable>(_ lease: ArtifactLease,
                                            _ read: () async throws -> Result) async throws -> Result {
        do { return try await read() }
        catch let failure as Failure { throw failure }
        catch { throw failure(error is CancellationError ? .cancelled : .unavailable, lease) }
    }

    private func check(_ lease: ArtifactLease, _ context: FrozenContext) throws {
        guard context.operationID == lease.operation.operationID else { throw failure(.staleGeneration, lease) }
        try lease.validate(operation: lease.operation, scope: context.scope, generations: context.generations, at: clock.now())
        if context.isExpired(at: wallClock()) { throw failure(.deadlineExceeded, lease) }
    }

    private func failure(_ code: FailureCode, _ input: ArtifactLease) -> Failure {
        bundleDiagnosticReleaseFailure(code, input)
    }
}

private struct BundleDiagnosticRelease {
    let binding: BundleDiagnosticBinding
    private var remaining = DiagnosticExport.maximumEntries

    init(binding: BundleDiagnosticBinding) {
        self.binding = binding
    }

    mutating func field(_ path: ArraySlice<String>, in fields: [BundleDiagnosticField]) throws -> Any {
        guard !path.isEmpty, path.count <= ArchivePolicy.maximumPathDepth,
              let name = path.first, fields.count <= DiagnosticExport.maximumEntries else { throw failure(.invalidInput) }
        let matches = fields.filter { $0.key == name }
        guard matches.count == 1, let selected = matches.first else { throw failure(.invalidInput) }
        try admit(selected)
        if path.count == 1 { return try value(selected, depth: 1) }
        switch selected.value {
        case .dictionary(let children), .list(let children): return try field(path.dropFirst(), in: children)
        default: throw failure(.invalidInput)
        }
    }

    mutating func object(_ fields: [BundleDiagnosticField], depth: UInt64) throws -> [String: Any] {
        guard fields.count <= remaining else { throw failure(.invalidInput) }
        var result: [String: Any] = [:]
        for field in fields {
            try admit(field)
            guard result[field.key] == nil else { throw failure(.invalidInput) }
            result[field.key] = try value(field, depth: depth)
        }
        return result
    }

    private mutating func value(_ field: BundleDiagnosticField, depth: UInt64) throws -> Any {
        guard depth < ArchivePolicy.maximumPathDepth else { throw failure(.invalidInput) }
        switch field.value {
        case .text(let text):
            guard text.utf8.count <= ArchivePolicy.maximumPathUTF8Bytes,
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw failure(.invalidInput)
            }
            return text
        case .integer(let number): return number
        case .flag(let flag): return flag
        case .list(let children):
            guard children.count <= remaining else { throw failure(.invalidInput) }
            var result: [Any] = []
            for child in children {
                try admit(child)
                result.append(try value(child, depth: depth + 1))
            }
            return result
        case .dictionary(let children): return try object(children, depth: depth + 1)
        case .withheld: throw failure(.userRejected)
        }
    }

    private mutating func admit(_ field: BundleDiagnosticField) throws {
        guard field.binding == binding else { throw failure(.staleGeneration) }
        guard field.release == .publicDiagnostic else { throw failure(.userRejected) }
        guard remaining > 0 else { throw failure(.invalidInput) }
        _ = try SanitizedFileName(field.key)
        remaining -= 1
    }

    private func failure(_ code: FailureCode) -> Failure {
        bundleDiagnosticReleaseFailure(code, binding.lease)
    }
}

private func bundleDiagnosticReleaseFailure(_ code: FailureCode, _ input: ArtifactLease) -> Failure {
    let cancelled = code == .cancelled
    return Failure(classification: .init(domain: cancelled ? .cancellation : .security, code: code, phase: .inspected,
        retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}
