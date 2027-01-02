import ByStoreWidgetShared
import Foundation
import SwiftUI

/// The widget offers a standard WidgetKit link to an app-owned confirmation.
/// The only transferred value is the bounded, public widget action.
struct RefreshActionIntent: View {
    private let destination: URL

    init(action: WidgetActionDTO) throws {
        destination = try Self.destination(for: action)
    }

    var body: some View {
        Link(destination: destination) {
            Image(systemName: "arrow.clockwise")
                .accessibilityLabel("Review App Refresh")
        }
    }

    nonisolated static func destination(for action: WidgetActionDTO) throws -> URL {
        guard action.kind == .openRefreshConfirmation, action.selectedApplication == nil else {
            throw WidgetWireError.malformed
        }
        var parts = URLComponents()
        parts.scheme = "bystore"
        parts.host = "action"
        parts.queryItems = [URLQueryItem(name: "widget-refresh", value: try action.encode().base64EncodedString())]
        guard let destination = parts.url else { throw WidgetWireError.malformed }
        return destination
    }
}
