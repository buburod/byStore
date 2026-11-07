import SwiftUI
import WidgetKit
import ByStoreWidgetShared

private struct WorkspaceEntry: TimelineEntry {
    let date: Date
}

private struct WorkspaceTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> WorkspaceEntry {
        WorkspaceEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (WorkspaceEntry) -> Void) {
        completion(WorkspaceEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WorkspaceEntry>) -> Void) {
        let entry = WorkspaceEntry(date: Date())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

private struct WorkspaceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: "com.example.bystore.local.widgets.workspace",
            provider: WorkspaceTimelineProvider()
        ) { _ in
            Text(WidgetProjectionDTO.namespaceName)
        }
        .configurationDisplayName("byStore")
        .description("Local widget workspace entry point.")
        .supportedFamilies([.systemSmall])
    }
}

@main
struct ByStoreWidgetBundle: WidgetBundle {
    var body: some Widget {
        WorkspaceWidget()
    }
}
