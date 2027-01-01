import PrimuseKit
import SwiftUI

/// 「只用于这首歌」(REQ-495)的界面文字,iPhone、iPad 与 Mac 的播放器、歌曲信息、设置共用。
enum SongSpeedPitchText {
    static let symbol = "pin"

    /// 「1.25× · 升降调 +2」「1× · 原调」;变速变调联动时是「+25% · +3.9 半音」。
    static func summary(_ value: MusicSpeedPitch) -> String {
        switch value.mode {
        case .independent:
            let speed = SpokenWordPlaybackRatePolicy.label(for: value.independentRate)
            let key = value.pitchSemitones == 0
                ? PlaybackPitchText.valueLabel(0)
                : PlaybackPitchText.menuTitle(value.pitchSemitones)
            return "\(speed) · \(key)"
        case .varispeed:
            let speed = VarispeedPolicy.signedPercentLabel(forRate: value.varispeedRate)
            return "\(speed) · \(VarispeedText.semitoneDisplay(forRate: value.varispeedRate))"
        }
    }

    /// 播放页速度键读屏读出来的现状;单独设过的歌最后带一句「只用于这首歌」,用着歌单、专辑的说是哪一种。
    @MainActor
    static func spokenValue(_ player: AudioPlayerService, rate: Float, audiblePitchSemitones: Int) -> String {
        let speedPitch = player.speedPitch
        var parts: [String]
        if player.isVarispeedEffective {
            parts = [
                VarispeedPolicy.signedPercentLabel(forRate: speedPitch.varispeedRate),
                VarispeedText.semitoneDisplay(forRate: speedPitch.varispeedRate),
            ]
        } else {
            parts = [String(format: "%.2f×", Double(rate))]
            if audiblePitchSemitones != 0 { parts.append(PlaybackPitchText.menuTitle(audiblePitchSemitones)) }
        }
        if speedPitch.isOnlyForThisSong {
            parts.append(String(localized: "song_speed_pitch_only_this_song"))
        } else if let collection = speedPitch.collection {
            parts.append(kindName(collection))
        }
        return parts.joined(separator: ", ")
    }

    /// 速度后面的短注:「仅这首」,或者用着歌单、专辑的那一份时是「歌单」「专辑」。跟着通用值时没有。
    @MainActor
    static func badge(_ player: AudioPlayerService) -> String? {
        let speedPitch = player.speedPitch
        if speedPitch.isOnlyForThisSong { return String(localized: "song_speed_pitch_badge") }
        return speedPitch.collection.map(kindName)
    }

    /// Mac「更多」里速度、升降调那两行的当前值,后面带短注。
    @MainActor
    static func rowValue(_ value: String, _ player: AudioPlayerService) -> String {
        marked(value, badge(player))
    }

    /// iPhone、iPad「更多」里速度那一行:原速时只写「播放速度」,变了速带上倍数。不跟着通用值的原速也写出来,
    /// 后面带同一个短注 —— 通用的那一档可能不是原速。
    static func speedRowTitle(rate: Float, badge: String?) -> String {
        let name = String(localized: "playback_rate")
        guard badge != nil || rate != 1 else { return name }
        return marked(String(format: "%@ %.2fx", name, rate), badge)
    }

    private static func marked(_ text: String, _ badge: String?) -> String {
        badge.map { "\(text) · \($0)" } ?? text
    }

    /// 投放、高保真直通时为什么不起作用;用得上时为 nil。
    static func unavailableMessage(_ availability: PlaybackPitchPolicy.Availability) -> String? {
        switch availability {
        case .casting: String(localized: "song_speed_pitch_unavailable_casting")
        case .highFidelity: String(localized: "song_speed_pitch_unavailable_high_fidelity")
        case .available, .appleMusic, .notOffered: nil
        }
    }

    /// 开关下面的小字。开着无缝播放或淡入淡出的人,打开后多说一句和前后歌曲怎么接。
    @MainActor
    static func note(_ player: AudioPlayerService) -> String {
        if player.isCastingMode { return String(localized: "song_speed_pitch_unavailable_casting") }
        var note = String(localized: "song_speed_pitch_only_this_song_note")
        if let collection = player.speedPitch.collection { note = inUseNote(collection) + "\n" + note }
        let settings = player.playbackSettings
        guard player.speedPitch.isOnlyForThisSong,
              settings.gaplessEnabled || settings.crossfadeEnabled else { return note }
        return note + "\n" + String(localized: "song_speed_pitch_transition_note")
    }

    /// 设置页改的是通用值。正在放的这首有自己的值、或者用着歌单、专辑的时,改了也听不出来,要说一声。
    @MainActor
    static func settingsNote(_ player: AudioPlayerService?) -> String? {
        guard let speedPitch = player?.speedPitch else { return nil }
        if speedPitch.isOnlyForThisSong { return String(localized: "song_speed_pitch_settings_note") }
        return speedPitch.collection == nil ? nil : String(localized: "collection_speed_pitch_settings_note")
    }
}

/// 速度、升降调菜单里的「只用于这首歌」,跟在升降调那几项后面。
///
/// 投放、高保真直通时照升降调那一项的做法不置灰:第二行写原因,点了弹说明。有声内容、电台不给这一项。
struct SongSpeedPitchMenuItem: View {
    let availability: PlaybackPitchPolicy.Availability
    let onShowUnavailableNotice: (_ title: String, _ message: String) -> Void

    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?

    var body: some View {
        if let speedPitch = player?.speedPitch, speedPitch.canBeOnlyForThisSong {
            if let message = SongSpeedPitchText.unavailableMessage(availability) {
                Button {
                    onShowUnavailableNotice(String(localized: "song_speed_pitch_only_this_song"), message)
                } label: {
                    label(detail: PlaybackPitchText.shortReason(availability))
                }
            } else {
                Toggle(isOn: Binding(snapshot: speedPitch.isOnlyForThisSong) { speedPitch.isOnlyForThisSong = $0 }) {
                    label(detail: String(localized: "song_speed_pitch_only_this_song_menu_note"))
                }
                .modifier(SongSpeedPitchMenuStaysOpen())
            }
        }
    }

    private func label(detail: String?) -> some View {
        Label {
            Text("song_speed_pitch_only_this_song")
            if let detail { Text(verbatim: detail) }
        } icon: {
            Image(systemName: SongSpeedPitchText.symbol)
        }
    }
}

/// 播放页速度键右上角的小图钉:正在放的这首用的是自己的速度与升降调。钉在原速的歌这颗键不亮,没有它就看不出来。
/// 读屏由那颗键的值念出来(`SongSpeedPitchText.spokenValue`)。
struct SongSpeedPitchKeyMark: View {
    let player: AudioPlayerService
    let style: NowPlayingControlStyle
    let appearance: NowPlayingAppearance
    let accent: Color

    var body: some View {
        if player.speedPitch.isOnlyForThisSong {
            // 挨着表盘的外圈,不压在上面。
            Image(systemName: "pin.fill")
                .font(.system(size: 8 * scale, weight: .bold))
                .foregroundStyle(tint)
                .offset(x: 12 * scale, y: -10 * scale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// 图标在 iPhone Duo 竖栏里跟着那一列放大,别处都差不多大。
    private var scale: CGFloat {
        if case .column(let itemSize) = style { max(1, itemSize / 44) } else { 1 }
    }

    /// 玻璃圆钮和全屏效果页的图标不用强调色,跟着它们。
    private var tint: Color {
        switch style {
        case .effectGlass(let ink), .effectPill(let ink): ink
        case .glass: appearance.primary
        case .bar, .wideBar, .edge, .header, .column: accent
        }
    }
}

/// 打开开关以后多半还要接着调数,菜单先别收起。
private struct SongSpeedPitchMenuStaysOpen: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.menuActionDismissBehavior(.disabled)
        #else
        content
        #endif
    }
}

/// 歌曲信息里的「速度与音调」:这首歌单独设过才有,旁边能改回通用设置。
struct SongSpeedPitchInfoRows: View {
    let song: Song

    private var store: SongSpeedPitchStore { .shared }

    var body: some View {
        if let value = store.value(for: song), SongSpeedPitchAvailability.supports(song) {
            let summary = SongSpeedPitchText.summary(value)
            #if os(macOS)
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Text("player_carousel_card_speed_pitch")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 120, alignment: .leading)
                Text(verbatim: summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(PMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("song_speed_pitch_use_general") { store.remove(for: song) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("songInfo.row.speedPitch")
            #else
            HStack(alignment: .firstTextBaseline) {
                Text("player_carousel_card_speed_pitch")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: summary)
                    .fontWeight(.medium)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("songInfo.row.speedPitch")
            Button("song_speed_pitch_use_general") { store.remove(for: song) }
            #endif
        }
    }
}

#if os(iOS)
/// 调音转轮「速度与音调」卡片最下面的「只用于这首歌」。
struct NowPlayingCarouselSongSpeedPitchRow: View {
    let appearance: NowPlayingAppearance

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let speedPitch = player.speedPitch
        if speedPitch.canBeOnlyForThisSong {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                    .overlay(appearance.primary.opacity(0.06))
                    .padding(.bottom, 6)
                HStack(spacing: 10) {
                    Image(systemName: SongSpeedPitchText.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(appearance.secondary)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    Toggle(isOn: Binding(snapshot: speedPitch.isOnlyForThisSong) { isOn in
                        pmWithAnimation(.control) { speedPitch.isOnlyForThisSong = isOn }
                    }) {
                        Text("song_speed_pitch_only_this_song")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(appearance.primary)
                    }
                    .tint(NowPlayingCarouselPanel.sound.tint)
                }
                Text(verbatim: SongSpeedPitchText.note(player))
                    .font(.caption)
                    .foregroundStyle(appearance.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif

#if os(macOS)
/// 「更多」里速度、升降调、Varispeed 三个面板最下面的「只用于这首歌」。
struct MacSongSpeedPitchToggle: View {
    let player: AudioPlayerService
    var horizontalPadding: CGFloat = 12

    var body: some View {
        let speedPitch = player.speedPitch
        if speedPitch.canBeOnlyForThisSong {
            VStack(alignment: .leading, spacing: 5) {
                Rectangle()
                    .fill(PMColor.divider)
                    .frame(height: 0.5)
                    .padding(.vertical, 4)
                Toggle(isOn: Binding(snapshot: speedPitch.isOnlyForThisSong) { speedPitch.isOnlyForThisSong = $0 }) {
                    Text("song_speed_pitch_only_this_song")
                        .font(.callout)
                        .foregroundStyle(PMColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(PMColor.brand)
                Text(verbatim: SongSpeedPitchText.note(player))
                    .font(.caption2)
                    .foregroundStyle(PMColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, horizontalPadding)
        }
    }
}
#endif
