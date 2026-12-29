import AppIntents
import ByStoreWidgetShared
import Foundation

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct WidgetInstalledAppEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Installed App"
    static let defaultQuery = WidgetInstalledAppQuery()

    let id: UUID
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct WidgetInstalledAppQuery: EntityQuery {
    private let session: WidgetIntentSession
    private let now: @Sendable () -> Date

    init() { self.init(session: .live) }

    init(session: WidgetIntentSession, now: @escaping @Sendable () -> Date = { Date() }) {
        self.session = session
        self.now = now
    }

    func entities(for identifiers: [UUID]) async throws -> [WidgetInstalledAppEntity] {
        try Task.checkCancellation()
        guard identifiers.count <= WidgetProjectionDTO.Snapshot.maximumApplications else { return [] }
        let exact = Set(identifiers)
        let rows = session.applications(at: now()).filter { exact.contains($0.id) }
        try Task.checkCancellation()
        return entities(rows)
    }

    func suggestedEntities() async throws -> [WidgetInstalledAppEntity] {
        try Task.checkCancellation()
        let rows = session.applications(at: now())
        let active = rows.filter { $0.activity == .active || $0.activity == .expired }
        try Task.checkCancellation()
        return entities(active.isEmpty ? rows : active)
    }

    private func entities(_ rows: [WidgetProjectionDTO.Snapshot.Application]) -> [WidgetInstalledAppEntity] {
        rows.sorted {
            if $0.displayName != $1.displayName { return $0.displayName < $1.displayName }
            return $0.id.uuidString < $1.id.uuidString
        }.map { .init(id: $0.id, name: $0.displayName) }
    }
}

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct SelectAppIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Select App"
    static let description = IntentDescription("Choose which installed app to display.")

    @Parameter(title: "App") var app: WidgetInstalledAppEntity?
}
