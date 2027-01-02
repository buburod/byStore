import ByStoreDomain
import ByStoreWidgetShared
import ByStoreWorkflows
import Foundation

/// App-owned ingress for the bounded WidgetKit navigation handoff. A route may
/// display a confirmation, and only the app's selected owner may admit refresh.
struct RefreshWidgetAction: Sendable {
    private let routing: WidgetRefreshRouting?
    private let confirm: WidgetRefreshRouting.Confirm
    private let now: @Sendable () -> Date

    init(routing: WidgetRefreshRouting?, confirm: @escaping WidgetRefreshRouting.Confirm,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.routing = routing
        self.confirm = confirm
        self.now = now
    }

    func offer(deadline: MonotonicDeadline) async throws -> WidgetActionDTO {
        guard let routing else { throw Self.failure(.unavailable) }
        let envelope = try await routing.offer(deadline: deadline)
        return try WidgetActionDTO(nonce: envelope.nonce.id, kind: .openRefreshConfirmation, expiresAt: envelope.expiresAt)
    }

    func perform(_ url: URL, deadline: MonotonicDeadline) async throws -> RefreshAllAndPartialResults.Result {
        if Task.isCancelled { throw Self.failure(.cancelled) }
        let maximumPayloadLength = ((WidgetActionDTO.maximumBytes + 2) / 3) * 4
        guard url.absoluteString.utf8.count <= maximumPayloadLength + 128,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "bystore", parts.host == "action", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 1, items[0].name == "widget-refresh",
              let payload = items[0].value, payload.utf8.count <= maximumPayloadLength,
              let bytes = Data(base64Encoded: payload), bytes.base64EncodedString() == payload else {
            throw Self.failure(.invalidInput)
        }
        let action: WidgetActionDTO
        do {
            action = try WidgetActionDTO.decode(bytes, at: now())
        } catch WidgetWireError.expired {
            throw Self.failure(.deadlineExceeded)
        } catch {
            throw Self.failure(.invalidInput)
        }
        guard action.kind == .openRefreshConfirmation, action.selectedApplication == nil else {
            throw Self.failure(.invalidInput)
        }
        guard let routing else { throw Self.failure(.unavailable) }
        return try await routing.route(nonce: .init(id: action.nonce), expiresAt: action.expiresAt,
            deadline: deadline, confirm: confirm)
    }

    private static func failure(_ code: FailureCode) -> Failure {
        .init(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
