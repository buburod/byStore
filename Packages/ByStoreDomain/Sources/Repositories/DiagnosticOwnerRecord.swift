import Foundation

/// Private P19 address. The scope is part of the key, even when two producers use the same event ID.
@_spi(PrivateStore)
public struct DiagnosticRecordKey: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    // The coding key stays stable for V25 log rows.
    private indirect enum LogBinding: Hashable, Codable, Sendable {
        case generations(ContextGenerations)
    }

    public enum Kind: String, Codable, Hashable, Sendable {
        case event
        case export
        case logWindow
        case history
    }

    public let scope: Scope
    public let kind: Kind
    public let id: UUID
    private let logBinding: LogBinding?

    public init(scope: Scope, kind: Kind, id: UUID) {
        self.scope = scope
        self.kind = kind
        self.id = id
        logBinding = nil
    }

    private init(scope: Scope, kind: Kind, generations: ContextGenerations) {
        self.scope = scope
        self.kind = kind
        id = scope.installationID.rawValue
        logBinding = .generations(generations)
    }

    public static func logWindow(scope: Scope, generations: ContextGenerations) -> Self {
        Self(scope: scope, kind: .logWindow, generations: generations)
    }

    public static func history(scope: Scope, generations: ContextGenerations) -> Self {
        Self(scope: scope, kind: .history, generations: generations)
    }

    public var description: String { "DiagnosticRecordKey(<redacted>)" }
    public var debugDescription: String { description }
}

/// The private M18 record carries only allowlisted event fields or an opaque protected export
/// reference. Tombstones preserve the event's identity. Live leases never enter this value.
@_spi(PrivateStore)
public struct DiagnosticOwnerRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Content: Hashable, Sendable {
        case event(SanitizedEvent?)
        case retainedExport(ProtectedFileReference)
        case logWindow(DiagnosticLogWindow)
        case history(DiagnosticHistory)
    }

    public let identity: DiagnosticRecordKey
    public let generations: ContextGenerations
    public let content: Content

    public init(identity: DiagnosticRecordKey, generations: ContextGenerations, content: Content) throws {
        let valid: Bool
        switch (identity.kind, content) {
        case (.event, .event):
            valid = true
        case (.export, .retainedExport(let file)):
            valid = file.id == identity.id && file.owner == .diagnostics && file.scope == identity.scope
                && file.generations == generations && file.byteCount <= DiagnosticExport.maximumByteCount
        case (.logWindow, .logWindow):
            valid = identity == .logWindow(scope: identity.scope, generations: generations)
        case (.history, .history):
            valid = identity == .history(scope: identity.scope, generations: generations)
        default:
            valid = false
        }
        guard valid, StoreRevision.generationsFit(generations, scope: identity.scope) else {
            throw Failure(classification: .init(domain: .persistence, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: identity.scope)
        }
        self.identity = identity
        self.generations = generations
        self.content = content
    }

    public var description: String { "DiagnosticOwnerRecord(<redacted>)" }
    public var debugDescription: String { description }
}
