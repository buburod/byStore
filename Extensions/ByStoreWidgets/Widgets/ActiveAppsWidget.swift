import AppIntents
import ByStoreWidgetShared
import Foundation
import SwiftUI
import UIKit
import WidgetKit

/// The numeric WidgetKit setting can be shared by multiple instances. The page is resolved by
/// the caller using the stable instance, and the renderer retains no per-process page state.
struct ActiveAppsWidgetPosition: Equatable, Sendable {
    let instance: UUID
    let numericID: Int64
    let page: Int
}

struct ActiveAppsWidgetEntry: TimelineEntry, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Status: Equatable, Sendable { case ready, empty, stale, unavailable, unsupported }
    struct Row: Identifiable, Sendable {
        enum Expiration: Equatable, Sendable { case expired, remainingDays(Int), unknown }

        let id: UUID
        let name: String
        let icon: Data?
        let expiration: Expiration
    }

    let date: Date
    let status: Status
    var rows: [Row] = []
    var position: ActiveAppsWidgetPosition?
    var pageCount = 0
    var refreshAfter: Date?
    var refreshPermissionExpiresAt: Date?

    var hasPreviousPage: Bool { (position?.page ?? 0) > 0 && pageCount > 0 }
    var hasNextPage: Bool { position.map { $0.page + 1 < pageCount } ?? false }

    func refreshRequest(nonce: UUID, at now: Date) throws -> WidgetActionDTO? {
        guard let expiry = refreshPermissionExpiresAt, now >= date, now < expiry else { return nil }
        return try .init(nonce: nonce, kind: .openRefreshConfirmation, expiresAt: expiry)
    }

    var description: String { "ActiveAppsWidgetEntry(<redacted>)" }
    var debugDescription: String { description }
}

struct ActiveAppsWidgetReader: Sendable {
    typealias Snapshot = WidgetProjectionDTO.Snapshot
    private let load: @Sendable (Date) -> Snapshot.Read
    private let icon: @Sendable (Snapshot.Icon) -> Data?
    private let calendar: Calendar
    private let rowsPerPage = 3

    init(root: URL?, calendar: Calendar = .autoupdatingCurrent) {
        self.init(load: { instant in
            guard let root else { return .unavailable(.missing) }
            return Snapshot.read(in: root, at: instant)
        }, icon: { reference in
            guard let root else { return nil }
            return Snapshot.readIcon(reference, in: root)
        }, calendar: calendar)
    }

    init(load: @escaping @Sendable (Date) -> Snapshot.Read,
         icon: @escaping @Sendable (Snapshot.Icon) -> Data?, calendar: Calendar) {
        self.load = load
        self.icon = icon
        self.calendar = calendar
    }

    func entry(position: ActiveAppsWidgetPosition?, supportsInteraction: Bool, at date: Date) -> ActiveAppsWidgetEntry {
        guard supportsInteraction else { return .init(date: date, status: .unsupported) }
        guard let position, (0...1_024).contains(position.page) else {
            return .init(date: date, status: .unavailable)
        }
        switch load(date) {
        case .unavailable: return .init(date: date, status: .unavailable)
        case .stale: return .init(date: date, status: .stale)
        case .current(let snapshot):
            guard date >= snapshot.lastUpdated, date < snapshot.expiresAt,
                  snapshot.condition == .current || snapshot.condition == .partial else {
                return .init(date: date, status: .unavailable)
            }
            return page(snapshot, position: position, at: date)
        }
    }

    private func page(_ snapshot: Snapshot, position: ActiveAppsWidgetPosition, at date: Date) -> ActiveAppsWidgetEntry {
        let eligible = snapshot.applications.filter { $0.activity == .active || $0.activity == .expired }
            .sorted {
                if $0.displayName != $1.displayName { return $0.displayName < $1.displayName }
                return $0.id.uuidString < $1.id.uuidString
            }
        var next = snapshot.expiresAt
        let rows = eligible.dropFirst(position.page * rowsPerPage).prefix(rowsPerPage).map { application in
            let status: ActiveAppsWidgetEntry.Row.Expiration
            if application.activity == .expired || (application.expirationDate.map { $0 <= date } ?? false) {
                status = .expired
            } else if let expiry = application.expirationDate {
                let today = calendar.startOfDay(for: date)
                let days = calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: expiry)).day
                status = days.map { .remainingDays(max(0, $0)) } ?? .unknown
                next = min(next, expiry)
                if let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) { next = min(next, tomorrow) }
            } else {
                status = .unknown
            }
            return ActiveAppsWidgetEntry.Row(id: application.id, name: application.displayName,
                icon: application.icon.flatMap(icon), expiration: status)
        }
        let offersRefresh = snapshot.condition == .current && snapshot.supportedActions.contains(.openRefreshConfirmation)
        return .init(date: date, status: rows.isEmpty ? .empty : .ready, rows: rows, position: position,
            pageCount: (eligible.count + rowsPerPage - 1) / rowsPerPage, refreshAfter: next,
            refreshPermissionExpiresAt: offersRefresh ? snapshot.expiresAt : nil)
    }
}

struct ActiveAppsWidgetContent<Controls: View>: View {
    let entry: ActiveAppsWidgetEntry
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        HStack(spacing: 12) {
            if entry.rows.isEmpty {
                Text(summary).font(.callout).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(entry.rows) { row in
                        HStack(spacing: 8) {
                            icon(row).resizable().scaledToFit()
                                .frame(width: 23, height: 23)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .accessibilityHidden(true)
                            Text(row.name).font(.caption.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(expiration(row.expiration)).font(.caption2).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if entry.hasPreviousPage || entry.hasNextPage || entry.refreshPermissionExpiresAt != nil {
                controls()
            }
        }
        .padding(8)
    }

    private var summary: LocalizedStringKey {
        switch entry.status {
        case .unsupported: "Requires iOS 17"
        case .unavailable: "Open byStore to load apps"
        case .stale: "App list out of date"
        case .empty: entry.pageCount == 0 ? "No active apps" : "No apps on this page"
        case .ready: "Active Apps"
        }
    }

    private func expiration(_ state: ActiveAppsWidgetEntry.Row.Expiration) -> LocalizedStringKey {
        switch state {
        case .expired: "Expired"
        case .unknown: "Expiration unknown"
        case .remainingDays(0): "Today"
        case .remainingDays(1): "1 day"
        case .remainingDays(let count): "\(count) days"
        }
    }

    private func icon(_ row: ActiveAppsWidgetEntry.Row) -> Image {
        if let data = row.icon, let image = UIImage(data: data) { return Image(uiImage: image) }
        return Image(systemName: "app")
    }
}

/// Intent concrete types and their paging binding are supplied at registration. This extension
/// reads the P20 snapshot and renders controls without importing private owner modules.
@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct ActiveAppsWidgetConfiguration<Selection: WidgetConfigurationIntent, Controls: View> {
    let reader: ActiveAppsWidgetReader
    let position: @Sendable (Selection) -> ActiveAppsWidgetPosition?
    @ViewBuilder let controls: (ActiveAppsWidgetEntry) -> Controls

    @MainActor var interactive: some WidgetConfiguration {
        AppIntentConfiguration(kind: activeAppsWidgetKind, intent: Selection.self,
            provider: ActiveAppsWidgetTimeline<Selection>(reader: reader, position: position)) { entry in
            ActiveAppsWidgetContent(entry: entry) { controls(entry) }
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Active Apps")
        .description("View active apps and check when they expire.")
        .supportedFamilies([.systemMedium])
    }
}

@MainActor var activeAppsLegacyConfiguration: some WidgetConfiguration {
    StaticConfiguration(kind: activeAppsWidgetKind, provider: UnsupportedActiveAppsWidgetTimeline()) { entry in
        ActiveAppsWidgetContent(entry: entry) { EmptyView() }
    }
    .configurationDisplayName("Active Apps")
    .description("Requires iOS 17 or later.")
    .supportedFamilies([.systemMedium])
}

private let activeAppsWidgetKind = "io.github.buburod.bystore.widget.active-apps"

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
private struct ActiveAppsWidgetTimeline<Selection: WidgetConfigurationIntent>: AppIntentTimelineProvider {
    let reader: ActiveAppsWidgetReader
    let position: @Sendable (Selection) -> ActiveAppsWidgetPosition?

    func placeholder(in context: Context) -> ActiveAppsWidgetEntry { .init(date: Date(), status: .unavailable) }

    func snapshot(for configuration: Selection, in context: Context) async -> ActiveAppsWidgetEntry {
        reader.entry(position: position(configuration), supportsInteraction: true, at: Date())
    }

    func timeline(for configuration: Selection, in context: Context) async -> Timeline<ActiveAppsWidgetEntry> {
        let value = reader.entry(position: position(configuration), supportsInteraction: true, at: Date())
        return Timeline(entries: [value], policy: value.refreshAfter.map { .after($0) } ?? .never)
    }
}

struct UnsupportedActiveAppsWidgetTimeline: TimelineProvider {
    func placeholder(in context: Context) -> ActiveAppsWidgetEntry { .init(date: Date(), status: .unsupported) }
    func getSnapshot(in context: Context, completion: @escaping (ActiveAppsWidgetEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<ActiveAppsWidgetEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}
