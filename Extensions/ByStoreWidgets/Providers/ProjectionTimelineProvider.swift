import ByStoreWidgetShared
import Foundation
import WidgetKit

struct ProjectionTimelineEntry: TimelineEntry, Sendable {
    enum Content: Equatable, Sendable {
        case current(WidgetProjectionDTO.Snapshot)
        case stale
        case unavailable
    }

    let date: Date
    let content: Content
}

/// Builds a bounded timeline from one complete P20 generation, plus a stale marker at its exact
/// expiry. WidgetKit can use precomputed transitions even if the next reload is deferred.
struct ProjectionTimelineProvider: TimelineProvider {
    typealias Snapshot = WidgetProjectionDTO.Snapshot
    private let read: @Sendable (Date) -> Snapshot.Read
    private let calendar: Calendar

    init(root: URL?, calendar: Calendar = .autoupdatingCurrent) {
        self.init(read: { date in
            guard let root else { return .unavailable(.missing) }
            return Snapshot.read(in: root, at: date)
        }, calendar: calendar)
    }

    init(read: @escaping @Sendable (Date) -> Snapshot.Read, calendar: Calendar) {
        self.read = read
        self.calendar = calendar
    }

    func placeholder(in context: Context) -> ProjectionTimelineEntry {
        .init(date: Date(), content: .unavailable)
    }

    func getSnapshot(in context: Context, completion: @escaping (ProjectionTimelineEntry) -> Void) {
        let now = Date()
        completion(timeline(at: now).entries[0])
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ProjectionTimelineEntry>) -> Void) {
        completion(timeline(at: Date()))
    }

    func timeline(at now: Date) -> Timeline<ProjectionTimelineEntry> {
        switch read(now) {
        case .stale: return Timeline(entries: [.init(date: now, content: .stale)], policy: .never)
        case .unavailable: return Timeline(entries: [.init(date: now, content: .unavailable)], policy: .never)
        case .current(let snapshot):
            guard now >= snapshot.lastUpdated, now < snapshot.expiresAt,
                  snapshot.condition == .current || snapshot.condition == .partial else {
                return Timeline(entries: [.init(date: now, content: .unavailable)], policy: .never)
            }
            return timeline(for: snapshot, from: now)
        }
    }

    private func timeline(for snapshot: Snapshot, from now: Date) -> Timeline<ProjectionTimelineEntry> {
        var dates: Set<Date> = [now]
        for application in snapshot.applications where application.activity == .active {
            if let expiry = application.expirationDate, expiry > now, expiry < snapshot.expiresAt {
                dates.insert(expiry)
            }
        }
        var midnight = calendar.startOfDay(for: now)
        // The wire admits at most seven days. Eight calendar boundaries include a shortened
        // daylight-saving day while keeping the work independent of the current civil clock.
        for _ in 0..<8 {
            guard let next = calendar.date(byAdding: .day, value: 1, to: midnight),
                  next > midnight, next > now, next < snapshot.expiresAt else { break }
            dates.insert(next)
            midnight = next
        }
        let entries = dates.sorted().map { ProjectionTimelineEntry(date: $0, content: .current(snapshot)) }
        let stale = ProjectionTimelineEntry(date: snapshot.expiresAt, content: .stale)
        return Timeline(entries: entries + [stale], policy: .after(snapshot.expiresAt))
    }
}
