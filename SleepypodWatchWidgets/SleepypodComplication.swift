import SwiftUI
import WidgetKit

/// A watch-face complication that opens the sleepypod watch app on the bed controls, so bed control is one tap
/// from the face. It shows no live bed state: the watch app reaches the pod through the iPhone over
/// WatchConnectivity, which a widget extension cannot use.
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
                .widgetURL(WatchLink.bed)
        }
        .configurationDisplayName("sleepypod")
        .description("Opens bed controls.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

/// The link a tap sends to the watch app. `RootView` opens the bed page on it.
enum WatchLink {
    static let bed = URL(string: "sleepypod://bed")!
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

/// The app's moon-over-bed mark, on a transparent background. On a tinted face it is desaturated and tinted
/// with the face instead of keeping its own colours.
private struct LogoMark: View {
    var body: some View {
        Image("LogoMark")
            .resizable()
            .widgetAccentedRenderingMode(.accentedDesaturated)
            .scaledToFit()
            .accessibilityLabel("sleepypod")
    }
}

struct LauncherView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCorner:
            ZStack {
                AccessoryWidgetBackground()
                LogoMark().padding(4)
            }
            .widgetLabel("sleepypod")
        case .accessoryInline:
            Text("sleepypod")
        case .accessoryRectangular:
            HStack(spacing: 10) {
                LogoMark()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("sleepypod")
                        .font(.custom("IBMPlexMono-Medm", size: 16))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.primary)
                    Text("BED")
                        .font(.custom("IBMPlexMono", size: 11))
                        .tracking(0.9)
                        .foregroundStyle(.secondary)
                        .widgetAccentable()
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("sleepypod, open bed controls")
        default:
            ZStack {
                AccessoryWidgetBackground()
                LogoMark().padding(6)
            }
        }
    }
}
