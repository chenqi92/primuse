import PrimuseKit
import SwiftUI

extension Notification.Name {
    static let primuseOpenNowPlayingCarouselSettings = Notification.Name("primuse.openNowPlayingCarouselSettings")
}

// MARK: - 面与卡片的名字、图标

extension NowPlayingCarouselPanel {
    var titleKey: LocalizedStringKey {
        switch self {
        case .sound: "player_carousel_face_sound"
        case .explore: "player_carousel_face_explore"
        case .upNext: "player_carousel_face_up_next"
        case .stage: "player_carousel_face_stage"
        case .lyrics: "player_carousel_face_lyrics"
        case .comments: "player_carousel_face_comments"
        }
    }

    var localizedTitle: String {
        switch self {
        case .sound: String(localized: "player_carousel_face_sound")
        case .explore: String(localized: "player_carousel_face_explore")
        case .upNext: String(localized: "player_carousel_face_up_next")
        case .stage: String(localized: "player_carousel_face_stage")
        case .lyrics: String(localized: "player_carousel_face_lyrics")
        case .comments: String(localized: "player_carousel_face_comments")
        }
    }

    /// 一句话说这一面是干什么的(设置页副标题)。
    var summaryKey: LocalizedStringKey {
        switch self {
        case .sound: "player_carousel_face_sound_summary"
        case .explore: "player_carousel_face_explore_summary"
        case .upNext: "player_carousel_face_up_next_summary"
        case .stage: "player_carousel_face_stage_summary"
        case .lyrics: "player_carousel_face_lyrics_summary"
        case .comments: "player_carousel_face_comments_summary"
        }
    }

    var symbolName: String {
        switch self {
        case .sound: "slider.horizontal.3"
        case .explore: "sparkles"
        case .upNext: "list.bullet.indent"
        case .stage: "music.mic"
        // 和播放页的歌词键同一个图标。
        case .lyrics: "text.bubble"
        case .comments: "bubble.left.and.text.bubble.right"
        }
    }

    /// 设置页图标底色、面里卡片图标与转动途中占位的主色。
    var tint: Color {
        switch self {
        case .sound: Color(red: 0.30, green: 0.52, blue: 1.0)
        case .explore: Color(red: 1.0, green: 0.60, blue: 0.20)
        case .upNext: Color(red: 0.20, green: 0.72, blue: 0.58)
        case .stage: Color(red: 1.0, green: 0.30, blue: 0.48)
        case .lyrics: Color(red: 0.62, green: 0.42, blue: 1.0)
        case .comments: Color(red: 0.22, green: 0.64, blue: 0.96)
        }
    }
}

extension NowPlayingCarouselCard {
    var titleKey: LocalizedStringKey {
        switch self {
        case .equalizer: "equalizer"
        case .audioEffects: "audio_effects"
        case .speedAndPitch: "player_carousel_card_speed_pitch"
        case .outputAndQuality: "player_carousel_card_output_quality"
        case .album: "player_carousel_card_album"
        case .artist: "player_carousel_card_artist"
        case .similarSongs: "similar_songs"
        case .playbackModes: "player_carousel_card_playback_modes"
        case .queue: "queue_title"
        case .karaoke: "karaoke_title"
        case .fullscreenEffects: "player_carousel_card_fullscreen_effects"
        }
    }

    var symbolName: String {
        switch self {
        case .equalizer: "slider.vertical.3"
        case .audioEffects: "waveform"
        case .speedAndPitch: "speedometer"
        case .outputAndQuality: "hifispeaker"
        case .album: "square.stack"
        case .artist: "music.mic"
        case .similarSongs: "sparkles"
        case .playbackModes: "repeat"
        case .queue: "list.bullet"
        case .karaoke: "music.mic.circle"
        case .fullscreenEffects: "viewfinder.rectangular"
        }
    }
}

#if os(iOS)
struct NowPlayingCarouselSettingsSheetModifier: ViewModifier {
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .primuseOpenNowPlayingCarouselSettings)) { _ in
                isPresented = true
            }
            .sheet(isPresented: $isPresented) {
                NavigationStack {
                    NowPlayingCarouselSettingsView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("done") { isPresented = false }
                            }
                        }
                }
            }
    }
}
#endif
