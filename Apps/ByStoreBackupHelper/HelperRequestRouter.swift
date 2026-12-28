import Foundation
import ByStoreWidgetShared

/// The helper receives its expected request and current grant from trusted composition.
/// The claim must consume the owner's one-use lease across helper processes.
actor HelperRequestRouter {
    typealias Transfer = HelperTransferDTO

    struct Admission: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        fileprivate let routerID: UUID
        let request: Transfer.Request

        fileprivate init(routerID: UUID, request: Transfer.Request) {
            self.routerID = routerID
            self.request = request
        }

        var description: String { "HelperRequestRouter.Admission(<redacted>)" }
        var debugDescription: String { description }
    }

    private let id = UUID()
    private let expected: Transfer.Request
    private let currentBinding: @Sendable () throws -> Transfer.Binding
    private let nowMilliseconds: @Sendable () -> UInt64
    private let claim: @Sendable (Transfer.Binding) async throws -> Bool
    private var claimStarted = false
    private var admitted = false
    private var returned = false

    init(
        expected: Transfer.Request,
        currentBinding: @escaping @Sendable () throws -> Transfer.Binding,
        nowMilliseconds: @escaping @Sendable () -> UInt64,
        claim: @escaping @Sendable (Transfer.Binding) async throws -> Bool
    ) {
        self.expected = expected
        self.currentBinding = currentBinding
        self.nowMilliseconds = nowMilliseconds
        self.claim = claim
    }

    func admit(_ bytes: Data) async throws -> Admission {
        let request = try Transfer.decodeRequest(bytes)
        guard request == expected else { throw Transfer.WireError.wrongScope }
        try checkCurrent(request.binding)
        guard !claimStarted else { throw Transfer.WireError.replayed }
        claimStarted = true
        let claimed: Bool
        do {
            claimed = try await claim(request.binding)
        } catch {
            if Task.isCancelled || error is CancellationError { throw Transfer.WireError.cancelled }
            throw Transfer.WireError.unavailable
        }
        try checkCurrent(request.binding)
        guard claimed else { throw Transfer.WireError.replayed }
        admitted = true
        return Admission(routerID: id, request: request)
    }

    func callback(
        for admission: Admission, manifest: Transfer.ManifestReceipt, callbackID: UUID
    ) throws -> Data {
        guard admitted, admission.routerID == id, manifest.backupRecordID == expected.backupRecordID else {
            throw Transfer.WireError.wrongScope
        }
        guard !returned else { throw Transfer.WireError.replayed }
        try checkCurrent(admission.request.binding)
        let bytes = try Transfer.encode(Transfer.Callback(binding: expected.binding, callbackID: callbackID, manifest: manifest))
        returned = true
        return bytes
    }

    func stageCopy(
        _ bytes: Data, callbackID: UUID, limits: ContainerCopyEngine.Limits = .init(),
        resolve: @Sendable (Admission) throws -> ContainerCopyEngine.Grant
    ) async throws -> (capture: ContainerCopyEngine.Capture, callback: Data) {
        let admission = try await admit(bytes)
        try checkCurrent(admission.request.binding)
        let grant = try resolve(admission)
        let capture = try ContainerCopyEngine().stage(admission, grant: grant, limits: limits) {
            try checkCurrent(admission.request.binding)
        }
        let receipt = try callback(for: admission, manifest: capture.receipt, callbackID: callbackID)
        return (capture, receipt)
    }

    private func checkCurrent(_ binding: Transfer.Binding) throws {
        if Task.isCancelled { throw Transfer.WireError.cancelled }
        let current: Transfer.Binding
        do {
            current = try currentBinding()
        } catch {
            throw Transfer.WireError.unavailable
        }
        guard current == binding else { throw Transfer.WireError.wrongScope }
        guard nowMilliseconds() < binding.expiresAtMilliseconds else { throw Transfer.WireError.expired }
    }
}
