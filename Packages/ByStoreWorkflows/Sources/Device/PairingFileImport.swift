import ByStoreDomain

/// Coordinates the confirmed, scoped file import. The result means the unverified candidate
/// was saved. Activation, protocol preference changes and device readiness are separate operations.
public struct PairingFileImport: Sendable {
    private let submit: @Sendable (PairingInput, DeviceID) async throws -> PairingRecordRef
    private let clock: any MonotonicClock

    public init(devices: any DeviceConnectivityPort, clock: any MonotonicClock) {
        self.init(clock: clock) { input, expected in
            try await devices.importRecord(input, expected: expected)
        }
    }

    public init(clock: any MonotonicClock,
                submit: @escaping @Sendable (PairingInput, DeviceID) async throws -> PairingRecordRef) {
        self.clock = clock
        self.submit = submit
    }

    public func run(_ input: PairingInput, expectedDevice: DeviceID) async throws -> PairingRecordRef {
        let context = input.context
        try input.validate(expectedDevice: expectedDevice, currentScope: context.scope,
                           currentGenerations: context.generations, at: clock.now())
        do {
            let result = try await submit(input, expectedDevice)
            // Confirmed local writes stay confirmed if the observer subsequently cancels.
            guard result.status == .unverified, result.peer.protocolKind == input.protocolKind,
                  result.identity.contentDigest == input.claimedDigest, result.formatVersion == input.formatVersion,
                  (try? result.validate(expectedDevice: expectedDevice, currentScope: context.scope,
                                        currentGenerations: context.generations)) != nil else {
                throw Self.uncertain(context)
            }
            return result
        } catch let failure as Failure {
            // A mismatched reply after submission cannot prove rejection or justify replay.
            if failure.effectCertainty == .unknown || failure.effectCertainty == .partial {
                throw Self.uncertain(context)
            }
            throw failure
        } catch {
            throw Self.uncertain(context)
        }
    }

    private static func uncertain(_ context: DeviceRequestContext) -> Failure {
        Failure(classification: FailureClassification(domain: .device, code: .unknownOutcome,
            phase: .committing, retry: .afterReconciliation, effectCertainty: .unknown,
            recoveryAction: .reconcileEffect),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
