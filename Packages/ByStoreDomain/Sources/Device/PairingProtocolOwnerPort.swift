import Foundation

/// M10's independent recorded selection and candidate availability for one device.
public struct PairingProtocolOwnerView: Equatable, Sendable, CustomDebugStringConvertible {
    public let scope: Scope
    public let revision: UInt64
    public let generations: ContextGenerations
    public let selected: PairingRecordRef?
    public let available: Set<PairingProtocol>

    public init(scope: Scope, revision: UInt64, generations: ContextGenerations,
                selected: PairingRecordRef?, available: Set<PairingProtocol>) throws {
        guard try SettingScope(identity: scope).kind == .device,
              selected.map({ $0.scope == scope && $0.generations == generations && $0.status == .authenticated }) ?? true else {
            throw Failure(classification: FailureClassification(domain: .device, code: .invalidInput,
                phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
        }
        self.scope = scope
        self.revision = revision
        self.generations = generations
        self.selected = selected
        self.available = available
    }

    public var debugDescription: String { "PairingProtocolOwnerView(<redacted>)" }
}

/// Scoped M10 admission backed by its existing repository and independent session authority.
public protocol PairingProtocolOwnerPort: Sendable {
    func protocolSelection(_ context: DeviceRequestContext) async throws -> PairingProtocolOwnerView
    func activateProtocol(_ record: PairingRecordRef, context: DeviceRequestContext,
                          expectedSelectionRevision: UInt64) async throws -> PairingProtocolOwnerView
}
