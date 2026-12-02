import SwiftUI
import WidgetKit

/// A watch-face complication that opens the sleepypod watch app, so bed control is one tap from the face.
/// It shows no live bed state: the watch app reaches the pod through the iPhone over WatchConnectivity,
/// which a widget extension cannot use.
@main
struct SleepypodWatchWidgets: WidgetBundle {
    var body: some Widget {
        SleepypodLauncher()
    }
}

struct SleepypodLauncher: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "SleepypodLauncher", provider: LauncherProvider()) { _ in
            LauncherView()
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("sleepypod")
        .description("Opens bed controls.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

struct LauncherEntry: TimelineEntry {
    let date: Date
}

struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry { LauncherEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (LauncherEntry) -> Void) {
        completion(LauncherEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: [LauncherEntry(date: .now)], policy: .never))
    }
}

struct LauncherView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCorner:
            Image(systemName: "bed.double.fill")
                .font(.title2)
                .widgetLabel("sleepypod")
        case .accessoryInline:
            Label("sleepypod", systemImage: "bed.double.fill")
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: "bed.double.fill").font(.title2)
                VStack(alignment: .leading) {
                    Text("sleepypod").font(.headline).widgetAccentable()
                    Text("Bed controls").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "bed.double.fill").font(.title3).widgetAccentable()
            }
        }
    }
}
