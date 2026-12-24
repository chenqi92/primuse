import SwiftUI
import PrimuseKit

/// 播放速度旁的「升降调」(#332)。iPhone 播放页的速度键和「更多」菜单里各放一个,紧跟在速度后面。
/// 单独成一个视图:播放页那条修饰链已经长到编译器推断不过来,菜单里的分支别再往那个文件里塞。
///
/// 用不了的时候(投放、高保真直通)不置灰:系统菜单里置灰的项点不动,所以第二行写原因,
/// 点了弹说明,高保真直通那条能一键切到音效输出。有声内容与电台保持原声,不给这一项。
struct NowPlayingPitchMenuItem: View {
    @Binding var semitones: Int
    let availability: PlaybackPitchPolicy.Availability
    let onShowUnavailableNotice: (_ title: String, _ message: String) -> Void

    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?

    var body: some View {
        switch availability {
        case .available:
            Picker(selection: Binding(
                get: { semitones },
                set: { newValue in
                    if player?.speedPitch.speedPitchMode == .varispeed {
                        player?.speedPitch.setSpeedPitchMode(.independent)
                    }
                    semitones = newValue
                }
            )) {
                ForEach(PlaybackPitchPolicy.choices, id: \.self) { value in
                    Text(verbatim: PlaybackPitchText.valueLabel(value)).tag(value)
                }
            } label: {
                Label(PlaybackPitchText.menuTitle(semitones), systemImage: PlaybackPitchText.symbol)
            }
            .pickerStyle(.menu)

            if let player {
                NowPlayingVarispeedMenuItem(speedPitch: player.speedPitch)
            }
        case .appleMusic, .casting, .highFidelity:
            Button {
                guard let message = PlaybackPitchText.message(availability) else { return }
                onShowUnavailableNotice(String(localized: "karaoke_key"), message)
            } label: {
                Label {
                    Text("karaoke_key")
                    if let reason = PlaybackPitchText.shortReason(availability) {
                        Text(verbatim: reason)
                    }
                } icon: {
                    Image(systemName: PlaybackPitchText.symbol)
                }
            }
        case .notOffered:
            EmptyView()
        }
    }
}

/// 播放页菜单里的 Varispeed 子菜单(#494): 模式切换、速度预设(减速 75% / 夜核 125% 等)、
/// 半音音高对齐(-12...+12 附精确百分比)与百分比微调。
struct NowPlayingVarispeedMenuItem: View {
    let speedPitch: MusicSpeedPitchControls

    var body: some View {
        let mode = speedPitch.speedPitchMode
        let rate = speedPitch.varispeedRate
        let currentPercent = VarispeedPolicy.percentChange(forRate: rate)

        Menu {
            Picker(
                selection: Binding(
                    get: { speedPitch.speedPitchMode },
                    set: { speedPitch.setSpeedPitchMode($0) }
                )
            ) {
                ForEach(PlaybackSpeedPitchMode.allCases) { option in
                    Text(verbatim: VarispeedText.modeTitle(option)).tag(option)
                }
            } label: {
                Text("speed_pitch_mode")
            }
            .pickerStyle(.inline)

            Section(String(localized: "varispeed_align_speed")) {
                ForEach(VarispeedPolicy.speedPresets) { preset in
                    let isSelected = mode == .varispeed
                        && VarispeedPolicy.matchingSpeedPreset(forRate: rate)?.id == preset.id
                    Button {
                        speedPitch.setVarispeed(speedPercent: Double(preset.speedPercent))
                    } label: {
                        if isSelected {
                            Label(VarispeedText.speedPresetMenuTitle(preset), systemImage: "checkmark")
                        } else {
                            Text(verbatim: VarispeedText.speedPresetMenuTitle(preset))
                        }
                    }
                }
            }

            Menu {
                ForEach(VarispeedPolicy.pitchPresets) { preset in
                    let isSelected = mode == .varispeed
                        && VarispeedPolicy.nearestSemitone(forRate: rate) == preset.semitones
                    Button {
                        speedPitch.setVarispeed(semitones: preset.semitones)
                    } label: {
                        if isSelected {
                            Label(VarispeedText.semitoneWithPercentLabel(preset), systemImage: "checkmark")
                        } else {
                            Text(verbatim: VarispeedText.semitoneWithPercentLabel(preset))
                        }
                    }
                }
            } label: {
                Label(
                    mode == .varispeed
                        ? "\(String(localized: "varispeed_align_pitch")) · \(VarispeedText.semitoneDisplay(forRate: rate))"
                        : String(localized: "varispeed_align_pitch"),
                    systemImage: PlaybackPitchText.symbol
                )
            }

            Menu {
                ForEach([5, 1, -1, -5], id: \.self) { step in
                    Button {
                        speedPitch.setVarispeed(percentChange: currentPercent + Double(step))
                    } label: {
                        Text(verbatim: String(format: "%+d%%", step))
                    }
                }
            } label: {
                Label(
                    "\(String(localized: "varispeed_percent")) \(VarispeedPolicy.signedPercentLabel(forRate: rate))",
                    systemImage: "percent"
                )
            }

            if mode == .varispeed && VarispeedPolicy.isActiveRate(rate) {
                Section {
                    Button(role: .destructive) {
                        speedPitch.resetVarispeed()
                    } label: {
                        Label("varispeed_reset", systemImage: "arrow.counterclockwise")
                    }
                }
            }
        } label: {
            Label(VarispeedText.menuTitle(mode: mode, rate: rate), systemImage: VarispeedText.symbol)
        }
    }
}

/// 升降调的界面文字,iPhone 与 Mac 的播放器菜单、设置共用。
enum PlaybackPitchText {
    static let symbol = "tuningfork"

    /// 「原调」或带正负号的半音数。
    static func valueLabel(_ semitones: Int) -> String {
        PlaybackPitchPolicy.signedLabel(semitones) ?? String(localized: "karaoke_key_original")
    }

    /// 菜单项的标题:原调时只写「升降调」,移了调就带上数,和旁边速度那一项同一写法。
    static func menuTitle(_ semitones: Int) -> String {
        let title = String(localized: "karaoke_key")
        guard let value = PlaybackPitchPolicy.signedLabel(semitones) else { return title }
        return "\(title) \(value)"
    }

    /// 菜单里第二行的短原因。Apple Music 时速度与升降调整项都不出现,用不到。
    static func shortReason(_ availability: PlaybackPitchPolicy.Availability) -> String? {
        switch availability {
        case .highFidelity: String(localized: "eq_menu_high_fidelity_unavailable")
        case .casting: String(localized: "playback_pitch_casting_unavailable")
        case .appleMusic, .available, .notOffered: nil
        }
    }

    /// 点了用不了的那一项弹出的说明。
    static func message(_ availability: PlaybackPitchPolicy.Availability) -> String? {
        switch availability {
        case .highFidelity: String(localized: "playback_pitch_unavailable_high_fidelity")
        case .casting: String(localized: "playback_pitch_unavailable_casting")
        case .appleMusic: String(localized: "playback_pitch_unavailable_apple_music")
        case .available, .notOffered: nil
        }
    }
}
