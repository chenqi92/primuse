#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 播放页歌名上方那一行末尾的音质标签:无损、Hi-Res、DSD,Apple Music 目录里带杜比全景声的再加一枚。
/// 写成文字、图标还是两样都有在「设置 › 外观 › 音质标签」里选;默认关着,那一行和以前一样。
/// 和「播放页显示音频信息」各管各的:把那一串格式、码率关掉,只留一枚标签也行。
struct MacNowPlayingQualityBadges: View {
    let player: AudioPlayerService
    let tint: Color
    @AppStorage(AudioQualityBadgeContent.macStorageKey) private var contentRawValue = ""

    var body: some View {
        ForEach(badges) { badge in
            NowPlayingAudioTag(symbol: badge.symbol, title: badge.words, tint: tint)
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: badge.spokenName))
                .accessibilityIdentifier("nowPlaying.qualityBadge")
        }
    }

    private var badges: [NowPlayingAudioTagBadgePolicy.TierBadge] {
        guard let song = player.currentSong else { return [] }
        return Self.badges(
            for: song,
            transcodePlan: player.activeTranscodePlan,
            isDownloading: player.iCloudDownloadingSongID == song.id,
            content: AudioQualityBadgeContent(rawValue: contentRawValue)
        )
    }

    /// 起播前还在从 iCloud 云盘下载时那一行写的是下载进度,不标;服务端转码时收到的是有损流,也不标。
    static func badges(
        for song: Song,
        transcodePlan: SourceTranscodePlan,
        isDownloading: Bool,
        content: AudioQualityBadgeContent?
    ) -> [NowPlayingAudioTagBadgePolicy.TierBadge] {
        guard let content, !isDownloading else { return [] }
        let isTranscoded = NowPlayingAudioInfoTextPolicy.transcodedStream(
            plan: transcodePlan, sourceSampleRate: song.sampleRate
        ) != nil
        return NowPlayingAudioTagBadgePolicy.tierBadges(for: song, isTranscoded: isTranscoded, content: content)
    }
}

/// Mac 设置 › 外观 › 播放器里选播放页音质标签的那一行。
struct MacPlayerQualityBadgeSettingsRow: View {
    @AppStorage(AudioQualityBadgeContent.macStorageKey) private var contentRawValue = ""

    /// 第一项是关闭,存成空字符串。
    static let options: [(value: String, label: String)] =
        [(value: "", label: "player_audio_info_off")]
        + AudioQualityBadgeContent.allCases.map { (value: $0.rawValue, label: $0.titleKey) }

    var body: some View {
        MacSTRow(
            String(localized: "audio_quality_badge_title"),
            help: String(localized: "audio_quality_badge_mac_help")
        ) {
            MacSTPicker(
                selection: Binding(
                    snapshot: AudioQualityBadgeContent(rawValue: contentRawValue)?.rawValue ?? "",
                    set: { contentRawValue = $0 }
                ),
                options: Self.options,
                width: 180
            )
        }
        .settingsAnchor("appearance.macQualityBadge")
    }
}
#endif
