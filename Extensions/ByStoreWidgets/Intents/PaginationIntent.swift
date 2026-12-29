import AppIntents
import Foundation
import WidgetKit

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct PaginationIntent: AppIntent {
    static let title: LocalizedStringResource = "Change Active Apps Page"
    static let isDiscoverable = false

    @Parameter(title: "Widget ID") var numericID: Int
    @Parameter(title: "Widget Instance") var instanceID: String
    @Parameter(title: "Widget Kind") var widgetKind: String
    @Parameter(title: "Direction") var direction: String
    @Parameter(title: "Page Token") var pageToken: String

    init() {}

    init(binding: WidgetPaginationBinding, direction: String) {
        numericID = binding.numericID
        instanceID = binding.instance.uuidString
        widgetKind = WidgetIntentSession.activeAppsKind
        self.direction = direction
        pageToken = binding.turnToken.uuidString
    }

    func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        if consume(in: .live, at: Date()) {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetIntentSession.activeAppsKind)
        }
        return .result()
    }

    func consume(in session: WidgetIntentSession, at now: Date) -> Bool {
        guard let instance = Self.opaqueID(instanceID), let token = Self.opaqueID(pageToken) else { return false }
        return session.turn(instance: instance, numericID: numericID, token: token, kind: widgetKind, direction: direction, at: now)
    }

    private static func opaqueID(_ value: String) -> UUID? {
        guard value.utf8.prefix(37).count == 36, let id = UUID(uuidString: value), id.uuidString == value,
              id != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) else { return nil }
        return id
    }
}
