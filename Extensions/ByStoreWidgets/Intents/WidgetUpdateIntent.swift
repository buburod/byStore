import AppIntents
import ByStoreWidgetShared
import Foundation

@available(iOS 17.0, iOSApplicationExtension 17.0, *)
struct WidgetUpdateIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Active Apps Settings"
    static let isDiscoverable = false

    @Parameter(title: "ID", default: 1) var numericID: Int?

    var effectiveNumericID: Int { numericID ?? 1 }

    /// The composition binds the independently registered instance identity. The optional OS
    /// number is never used as a unique instance key or as authorization.
    func page(instance: UUID, at now: Date, session: WidgetIntentSession = .live) -> WidgetPaginationBinding? {
        session.page(instance: instance, numericID: effectiveNumericID, at: now)
    }
}

struct WidgetPaginationBinding: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let instance: UUID
    let numericID: Int
    let page: Int
    let pageCount: Int
    let turnToken: UUID

    var description: String { "WidgetPaginationBinding(<redacted>)" }
    var debugDescription: String { description }
}

/// One in-memory presentation session. A new process or admitted projection root has no page
/// history. The root is supplied by the owning widget composition, never by an intent parameter.
final class WidgetIntentSession: @unchecked Sendable {
    typealias Snapshot = WidgetProjectionDTO.Snapshot
    static let live = WidgetIntentSession()
    static let activeAppsKind = "io.github.buburod.bystore.widget.active-apps"

    private struct Slot {
        let binding: WidgetPaginationBinding
        let projectionRevision: UInt64
        let updatedAt: Date
    }

    private let lock = NSLock()
    private var read: @Sendable (Date) -> Snapshot.Read
    private var pages: [UUID: Slot] = [:]
    private let maximumInstances = 256
    private let rowsPerPage = 3

    init(read: @escaping @Sendable (Date) -> Snapshot.Read = { _ in .unavailable(.missing) }) {
        self.read = read
    }

    func setAdmittedProjectionRoot(_ root: URL?) {
        lock.lock()
        defer { lock.unlock() }
        read = { now in
            guard let root else { return .unavailable(.missing) }
            return Snapshot.read(in: root, at: now)
        }
        pages.removeAll()
    }

    func applications(at now: Date) -> [Snapshot.Application] {
        lock.lock()
        defer { lock.unlock() }
        return current(at: now)?.applications ?? []
    }

    func page(instance: UUID, numericID: Int, at now: Date) -> WidgetPaginationBinding? {
        lock.lock()
        defer { lock.unlock() }
        guard !Task.isCancelled, let snapshot = current(at: now) else { return nil }
        if let existing = pages[instance] {
            guard snapshot.revision >= existing.projectionRevision else { return nil }
            if snapshot.revision == existing.projectionRevision, existing.updatedAt == snapshot.lastUpdated,
               existing.binding.numericID == numericID {
                return existing.binding
            }
        } else if pages.count >= maximumInstances {
            return nil
        }

        let pageCount = activePageCount(snapshot)
        let binding = WidgetPaginationBinding(instance: instance, numericID: numericID, page: 0,
            pageCount: pageCount, turnToken: UUID())
        pages[instance] = Slot(binding: binding, projectionRevision: snapshot.revision, updatedAt: snapshot.lastUpdated)
        return binding
    }

    /// Only a button issued for the exact current instance and rendered page can make one turn.
    /// No pages are created by inbound events, including callbacks arriving after process restart.
    func turn(instance: UUID, numericID: Int, token: UUID, kind: String, direction: String, at now: Date) -> Bool {
        guard direction.utf8.prefix(5).count < 5, direction == "up" || direction == "down",
              kind.utf8.prefix(Self.activeAppsKind.utf8.count + 1).count == Self.activeAppsKind.utf8.count,
              kind == Self.activeAppsKind else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard !Task.isCancelled, let slot = pages[instance],
              slot.binding.numericID == numericID, slot.binding.turnToken == token,
              let snapshot = current(at: now), snapshot.revision == slot.projectionRevision,
              snapshot.lastUpdated == slot.updatedAt else { return false }
        let page = slot.binding.page
        let next = direction == "up" ? page - 1 : page + 1
        guard next >= 0, next < slot.binding.pageCount else { return false }
        let binding = WidgetPaginationBinding(instance: instance, numericID: numericID, page: next,
            pageCount: slot.binding.pageCount, turnToken: UUID())
        pages[instance] = Slot(binding: binding, projectionRevision: slot.projectionRevision, updatedAt: slot.updatedAt)
        return true
    }

    private func current(at now: Date) -> Snapshot? {
        guard case .current(let snapshot) = read(now), now >= snapshot.lastUpdated, now < snapshot.expiresAt,
              snapshot.condition == .current || snapshot.condition == .partial else { return nil }
        return snapshot
    }

    private func activePageCount(_ snapshot: Snapshot) -> Int {
        let count = snapshot.applications.reduce(into: 0) { count, row in
            if row.activity == .active || row.activity == .expired { count += 1 }
        }
        return (count + rowsPerPage - 1) / rowsPerPage
    }
}
