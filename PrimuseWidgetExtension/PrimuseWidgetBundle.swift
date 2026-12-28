import WidgetKit
import SwiftUI
#if os(iOS)
import AppIntents
import PrimuseKit
#endif

@main
struct PrimuseWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        // 1.11.3(98) 之前那版正在播放: 方封面、渐变画布, 和现在的唱片套样式并列。
        NowPlayingClassicWidget()
        // 大封面版的正在播放(#143)与资料库「收藏」, 目前只上 iPhone / iPad。
        #if os(iOS)
        CoverPlayerWidget()
        PinnedFavoritesWidget()
        #endif
        QuickAccessWidget()
        ListeningWidgetsBundle().body
        LyricsWidget()
        // 统计/音乐源/年度报告目前只有 macOS 主 App 往 App Group 写数据。
        #if os(macOS)
        ListeningStatsWidget()
        MusicSourcesWidget()
        YearInReviewWidget()
        #endif
        // iOS 18+ 控制中心 / 锁屏 Action Button 入口 (macOS 无此 API)
        #if os(iOS)
        #if DEBUG
        LyricsLiveActivityWidget()
        #endif
        if #available(iOS 18.0, *) {
            PrimusePlayPauseControl()
            PrimuseShuffleControl()
            PrimuseNextControl()
            PrimusePreviousControl()
            PrimuseAppVolumeControl()
            PrimuseAppVolumeDownControl()
            PrimuseAppVolumeUpControl()
            PrimuseMixWithOthersControl()
        }
        #endif
    }
}

/// 听书、播客、电台和收听台。`WidgetBundle` 的结果构建器一层最多十个，这几个收在一个
/// 子包里、在主包里只占一个位置。
struct ListeningWidgetsBundle: WidgetBundle {
    var body: some Widget {
        SpokenWordShelfWidget()
        PodcastWidget()
        RecentPodcastWidget()
        RadioWidget()
        ListeningDeskWidget()
    }
}

#if os(iOS)
// MARK: - App volume

private struct AppVolumeValueProvider: ControlValueProvider {
    var previewValue: Int? { 50 }

    func currentValue() async throws -> Int? {
        AppVolumeControlState.percent(in: UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier))
    }
}

@MainActor
private func appVolumeControl(increase: Bool) -> some ControlWidgetConfiguration {
    let title = increase ? PMString("ext.control.appVolumeUp") : PMString("ext.control.appVolumeDown")
    let symbol = increase ? "speaker.plus.fill" : "speaker.minus.fill"
    let kind = increase ? AppVolumeControlState.upKind : AppVolumeControlState.downKind
    return StaticControlConfiguration(kind: kind, provider: AppVolumeValueProvider()) { percent in
        let level = percent.map { (Double($0) / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "—"
        ControlWidgetButton(title, action: PrimuseAdjustAppVolumeIntent(increase: increase)) { _ in
            Label(level, systemImage: symbol)
                .controlWidgetStatus(level)
        }
        .disabled(percent == nil)
    }
    .displayName("\(title)")
    .description("\(PMString("ext.control.appVolume.description"))")
}

struct PrimuseAppVolumeDownControl: ControlWidget {
    var body: some ControlWidgetConfiguration { appVolumeControl(increase: false) }
}

struct PrimuseAppVolumeUpControl: ControlWidget {
    var body: some ControlWidgetConfiguration { appVolumeControl(increase: true) }
}
#endif
