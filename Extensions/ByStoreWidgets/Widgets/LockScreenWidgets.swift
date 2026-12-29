import ByStoreWidgetShared
import Foundation
import Intents
import SwiftUI
import UIKit
import WidgetKit

enum LockScreenWidgetStyle: String, Sendable {
    case icon
    case text

    var kind: String { "io.github.buburod.bystore.widget.lock-screen-\(rawValue)" }

    var title: LocalizedStringKey {
        switch self {
        case .icon: "App Expiration Icon"
        case .text: "App Expiration"
        }
    }
}

struct LockScreenWidgetEntry: TimelineEntry, Sendable {
    enum Status: Equatable, Sendable {
        case unsupported
        case unavailable
        case stale
        case expired
        case inactive
        case remainingDays(Int)
    }

    let date: Date
    let name: String?
    let status: Status
    let icon: Data?
    let refreshAfter: Date?

    init(date: Date, status: Status, name: String? = nil, icon: Data? = nil, refreshAfter: Date? = nil) {
        self.date = date
        self.name = name
        self.status = status
        self.icon = icon
        self.refreshAfter = refreshAfter
    }
}

struct LockScreenWidgetReader: Sendable {
    typealias Snapshot = WidgetProjectionDTO.Snapshot
    private let load: @Sendable (Date) -> Snapshot.Read
    private let icon: @Sendable (Snapshot.Icon) -> Data?
    private let calendar: Calendar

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

    func entry(selection: UUID?, supportsFamily: Bool, at date: Date) -> LockScreenWidgetEntry {
        guard supportsFamily else { return .init(date: date, status: .unsupported) }
        guard let selection else { return .init(date: date, status: .unavailable) }
        switch load(date) {
        case .unavailable: return .init(date: date, status: .unavailable)
        case .stale: return .init(date: date, status: .stale)
        case .current(let projection):
            guard (projection.condition == .current || projection.condition == .partial),
                  let app = projection.applications.first(where: { $0.id == selection }) else {
                return .init(date: date, status: .unavailable)
            }
            return item(app, at: date, expiresAt: projection.expiresAt)
        }
    }

    private func item(_ app: Snapshot.Application, at date: Date, expiresAt: Date) -> LockScreenWidgetEntry {
        let status: LockScreenWidgetEntry.Status
        var next = expiresAt
        if app.activity == .expired || (app.expirationDate.map { $0 <= date } ?? false) {
            status = .expired
        } else if app.activity == .inactive {
            status = .inactive
        } else if app.activity == .active, let expiry = app.expirationDate,
                  let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                    to: calendar.startOfDay(for: expiry)).day, days >= 0 {
            status = .remainingDays(days)
            next = min(expiry, expiresAt)
            if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) {
                next = min(next, tomorrow)
            }
        } else {
            status = .unavailable
        }
        return .init(date: date, status: status, name: app.displayName, icon: app.icon.flatMap(icon), refreshAfter: next)
    }
}

struct LockScreenWidgetContent: View {
    let entry: LockScreenWidgetEntry
    let style: LockScreenWidgetStyle

    var body: some View {
        VStack(spacing: 2) {
            if style == .icon {
                if let data = entry.icon, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: 19, height: 19).accessibilityHidden(true)
                } else {
                    Image(systemName: "app").accessibilityHidden(true)
                }
            }
            statusText
                .font(.caption2.weight(.semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.65)
                .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(entry.name ?? "App Expiration"))
        .accessibilityValue(statusText)
    }

    private var statusText: Text {
        switch entry.status {
        case .unsupported: Text("Requires iOS 16")
        case .unavailable: Text("Unavailable")
        case .stale: Text("Out of date")
        case .expired: Text("Expired")
        case .inactive: Text("Inactive")
        case .remainingDays(0): Text("Today")
        case .remainingDays(1): Text("1 day")
        case .remainingDays(let days): Text("\(days) days")
        }
    }
}

struct LockScreenWidgetConfiguration<Selection: INIntent> {
    let style: LockScreenWidgetStyle
    let reader: LockScreenWidgetReader
    let selection: @Sendable (Selection) -> UUID?

    @MainActor var body: some WidgetConfiguration {
        if #available(iOS 16.0, *) {
            return IntentConfiguration(kind: style.kind, intent: Selection.self,
                provider: LockScreenSelectionTimeline(reader: reader, selection: selection)) { entry in
                if #available(iOS 17.0, *) {
                    LockScreenWidgetContent(entry: entry, style: style).containerBackground(.clear, for: .widget)
                } else {
                    LockScreenWidgetContent(entry: entry, style: style)
                }
            }
            .configurationDisplayName(style.title)
            .description("View the selected app’s expiration on the Lock Screen.")
            .supportedFamilies([.accessoryCircular])
        }
        return StaticConfiguration(kind: style.kind, provider: UnsupportedLockScreenTimeline()) { entry in
            LockScreenWidgetContent(entry: entry, style: style)
        }
        .configurationDisplayName(style.title)
        .description("Requires iOS 16 or later.")
        .supportedFamilies([.systemSmall])
    }
}

private struct LockScreenSelectionTimeline<Selection: INIntent>: IntentTimelineProvider {
    let reader: LockScreenWidgetReader
    let selection: @Sendable (Selection) -> UUID?

    func placeholder(in context: Context) -> LockScreenWidgetEntry { .init(date: Date(), status: .unavailable) }

    func getSnapshot(for configuration: Selection, in context: Context,
                     completion: @escaping (LockScreenWidgetEntry) -> Void) {
        completion(reader.entry(selection: selection(configuration), supportsFamily: true, at: Date()))
    }

    func getTimeline(for configuration: Selection, in context: Context,
                     completion: @escaping (Timeline<LockScreenWidgetEntry>) -> Void) {
        let entry = reader.entry(selection: selection(configuration), supportsFamily: true, at: Date())
        completion(Timeline(entries: [entry], policy: entry.refreshAfter.map { .after($0) } ?? .never))
    }
}

private struct UnsupportedLockScreenTimeline: TimelineProvider {
    func placeholder(in context: Context) -> LockScreenWidgetEntry { .init(date: Date(), status: .unsupported) }

    func getSnapshot(in context: Context, completion: @escaping (LockScreenWidgetEntry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LockScreenWidgetEntry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}
