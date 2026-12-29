import AppIntents
import ByStoreWidgetShared
import Foundation
import Intents
import SwiftUI
import UIKit
import WidgetKit

struct AppDetailEntry: TimelineEntry, Sendable {
    enum Content: Equatable, Sendable {
        case chooseApplication
        case unavailable
        case unsupported
        case selected(name: String, status: Status, icon: Data?)
    }

    enum Status: Equatable, Sendable {
        case active(Date?)
        case expired
        case inactive
        case limited
        case stale
    }

    let date: Date
    let content: Content
    let refreshAfter: Date?
}

/// The composition supplies the resolved P20 group. The reader can also take a bounded
/// fixture, which exercises the same selection and rendering code in the app-hosted suite.
struct AppDetailEntryReader: Sendable {
    typealias Snapshot = WidgetProjectionDTO.Snapshot

    private let load: @Sendable (Date) -> Snapshot.Read
    private let icon: @Sendable (Snapshot.Icon) -> Data?

    init(root: URL?) {
        self.init(load: { instant in
            guard let root else { return .unavailable(.missing) }
            return Snapshot.read(in: root, at: instant)
        }, icon: { reference in
            guard let root else { return nil }
            return Snapshot.readIcon(reference, in: root)
        })
    }

    init(load: @escaping @Sendable (Date) -> Snapshot.Read, icon: @escaping @Sendable (Snapshot.Icon) -> Data?) {
        self.load = load
        self.icon = icon
    }

    func placeholder(at date: Date) -> AppDetailEntry {
        AppDetailEntry(date: date, content: .chooseApplication, refreshAfter: nil)
    }

    func entry(selection: UUID?, configurationAvailable: Bool = true, at date: Date) -> AppDetailEntry {
        guard configurationAvailable else { return .init(date: date, content: .unsupported, refreshAfter: nil) }
        guard let selection else { return placeholder(at: date) }
        let snapshot: Snapshot
        let isStale: Bool
        switch load(date) {
        case .unavailable:
            return .init(date: date, content: .unavailable, refreshAfter: nil)
        case .stale(let value):
            snapshot = value
            isStale = true
        case .current(let value):
            snapshot = value
            isStale = false
        }
        guard snapshot.condition == .current || snapshot.condition == .partial,
              let item = snapshot.applications.first(where: { $0.id == selection }) else {
            return .init(date: date, content: .unavailable, refreshAfter: nil)
        }

        let status: AppDetailEntry.Status
        if isStale { status = .stale }
        else if item.activity == .expired || (item.expirationDate.map { $0 <= date } ?? false) { status = .expired }
        else if snapshot.condition == .partial || item.activity == .unknown { status = .limited }
        else if item.activity == .inactive { status = .inactive }
        else { status = .active(item.expirationDate) }

        let refreshAfter: Date?
        if isStale {
            refreshAfter = nil
        } else if case .active(let expiry?) = status {
            refreshAfter = min(expiry, snapshot.expiresAt)
        } else {
            refreshAfter = snapshot.expiresAt
        }
        return .init(date: date, content: .selected(name: item.displayName, status: status,
            icon: item.icon.flatMap(icon)), refreshAfter: refreshAfter)
    }

    func timeline(selection: UUID?, at date: Date) -> Timeline<AppDetailEntry> {
        let entry = entry(selection: selection, at: date)
        return Timeline(entries: [entry], policy: entry.refreshAfter.map { .after($0) } ?? .never)
    }
}

struct AppDetailWidgetContent: View {
    let entry: AppDetailEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch entry.content {
            case .chooseApplication:
                empty("Choose an app", guidance: "Edit this widget to select an installed app.")
            case .unavailable:
                empty("App status unavailable", guidance: "Open byStore to update this widget.")
            case .unsupported:
                empty("Widget configuration unavailable", guidance: "Open byStore to view app status.")
            case let .selected(name, status, icon):
                if let icon, let image = UIImage(data: icon) {
                    Image(uiImage: image).resizable().scaledToFit().frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "app").font(.title2).accessibilityHidden(true)
                }
                Text(name).font(.headline).lineLimit(2).layoutPriority(1)
                detail(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding()
        .accessibilityElement(children: .combine)
    }

    private func empty(_ title: LocalizedStringKey, guidance: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(guidance).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func detail(_ status: AppDetailEntry.Status) -> some View {
        switch status {
        case .active(let expiry?):
            VStack(alignment: .leading, spacing: 2) {
                Text("Expires")
                Text(expiry, style: .relative)
            }
        case .active(nil): Text("Active")
        case .expired: Text("Expired")
        case .inactive: Text("Inactive")
        case .limited: Text("Status incomplete")
        case .stale: Text("Last update is out of date")
        }
    }
}

/// The legacy OS intent supplies its selected opaque ID. M16 never persists selection.
struct AppDetailLegacyWidget<Selection: INIntent> {
    let reader: AppDetailEntryReader
    let selection: @Sendable (Selection) -> UUID?

    @MainActor var body: some WidgetConfiguration {
        IntentConfiguration(kind: appDetailWidgetKind, intent: Selection.self,
            provider: LegacyAppDetailTimeline(reader: reader, selection: selection)) { entry in
            AppDetailWidgetContent(entry: entry)
        }
        .configurationDisplayName("App Status")
        .description("View an installed app’s status and expiration.")
        .supportedFamilies([.systemSmall])
    }
}

private struct LegacyAppDetailTimeline<Selection: INIntent>: IntentTimelineProvider {
    let reader: AppDetailEntryReader
    let selection: @Sendable (Selection) -> UUID?

    func placeholder(in context: Context) -> AppDetailEntry { reader.placeholder(at: Date()) }

    func getSnapshot(for configuration: Selection, in context: Context, completion: @escaping (AppDetailEntry) -> Void) {
        completion(reader.entry(selection: selection(configuration), at: Date()))
    }

    func getTimeline(for configuration: Selection, in context: Context, completion: @escaping (Timeline<AppDetailEntry>) -> Void) {
        completion(reader.timeline(selection: selection(configuration), at: Date()))
    }
}

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct AppDetailModernWidget<Selection: WidgetConfigurationIntent> {
    let reader: AppDetailEntryReader
    let selection: @Sendable (Selection) -> UUID?

    @MainActor var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: appDetailWidgetKind, intent: Selection.self,
            provider: ModernAppDetailTimeline(reader: reader, selection: selection)) { entry in
            AppDetailWidgetContent(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("App Status")
        .description("View an installed app’s status and expiration.")
        .supportedFamilies([.systemSmall])
        .contentMarginsDisabled()
    }
}

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
private struct ModernAppDetailTimeline<Selection: WidgetConfigurationIntent>: AppIntentTimelineProvider {
    let reader: AppDetailEntryReader
    let selection: @Sendable (Selection) -> UUID?

    func placeholder(in context: Context) -> AppDetailEntry { reader.placeholder(at: Date()) }

    func snapshot(for configuration: Selection, in context: Context) async -> AppDetailEntry {
        reader.entry(selection: selection(configuration), at: Date())
    }

    func timeline(for configuration: Selection, in context: Context) async -> Timeline<AppDetailEntry> {
        reader.timeline(selection: selection(configuration), at: Date())
    }
}

private let appDetailWidgetKind = "io.github.buburod.bystore.widget.app-detail"
