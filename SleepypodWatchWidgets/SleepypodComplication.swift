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

/// Matches the app: the moon-over-bed mark and IBM Plex Mono, with the dark-theme text colours.
private enum Look {
    static let text1 = Color(red: 0xEC / 255, green: 0xEC / 255, blue: 0xEC / 255)
    static let text2 = Color(red: 0x8B / 255, green: 0x8B / 255, blue: 0x92 / 255)
    static let warm = Color(red: 0xE0 / 255, green: 0x97 / 255, blue: 0x6A / 255)

    static func mono(_ size: CGFloat, medium: Bool = false) -> Font {
        .custom(medium ? "IBMPlexMono-Medm" : "IBMPlexMono", size: size)
    }
}

private struct LogoMark: View {
    var body: some View {
        Image("LogoIcon")
            .resizable()
            .widgetAccentedRenderingMode(.fullColor)
            .scaledToFit()
            .padding(2)
    }
}

struct LauncherView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCorner:
            LogoMark()
                .clipShape(Circle())
                .widgetLabel {
                    Text("sleepypod").font(Look.mono(12))
                }
        case .accessoryInline:
            Text("sleepypod")
        case .accessoryRectangular:
            HStack(spacing: 10) {
                LogoMark()
                    .frame(width: 44, height: 44)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("sleepypod").font(Look.mono(16, medium: true)).foregroundStyle(Look.text1)
                    Text("BED").font(Look.mono(11)).tracking(0.9).foregroundStyle(Look.warm).widgetAccentable()
                }
                Spacer(minLength: 0)
            }
        default:
            LogoMark().clipShape(Circle())
        }
    }
}
