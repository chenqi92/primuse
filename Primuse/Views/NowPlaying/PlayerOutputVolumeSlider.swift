#if os(iOS)
import SwiftUI
import PrimuseKit

/// 播放页音量条:默认是系统音量;打开「应用内音量」后改调 Primuse 自己的音量(#463),在系统音量之上再压低。
/// 投放时声音在音箱上出,调的是音箱自己的音量(#81)。Apple Music 歌曲仍是系统音量。
struct PlayerOutputVolumeSlider: View {
    @Environment(AudioPlayerService.self) private var player
    var trackStyle: PlayerVolumeTrackStyle
    var fillTint: Color?
    var fillGradient: [Color]
    /// 拖动中只改音量不落盘,松手存一次。
    @State private var isEditing = false

    var body: some View {
        if let speaker = player.castingVolume {
            // 还没读到、音箱不让调时是灰的,拖不动。
            slider(Binding(get: { Double(speaker.level ?? 0) }, set: { speaker.set(Float($0)) }))
                .disabled(speaker.level == nil)
                .opacity(speaker.level == nil ? 0.4 : 1)
        } else if player.showsApplicationVolume {
            slider(Binding(
                get: { ApplicationVolumeCurve.position(forGain: player.audioEngine.userVolume) },
                set: {
                    player.setPlaybackVolume(
                        ApplicationVolumeCurve.gain(forPosition: $0),
                        persist: !isEditing
                    )
                }
            )) { editing in
                isEditing = editing
                if !editing { player.audioEngine.persistVolume() }
            }
        } else {
            #if targetEnvironment(simulator)
            // 模拟器里没有系统音量条。
            slider(Binding(get: { Double(player.audioEngine.userVolume) }, set: { player.setPlaybackVolume(Float($0)) }))
            #else
            SystemVolumeSlider(trackStyle: trackStyle, fillTint: fillTint, fillGradient: fillGradient)
            #endif
        }
    }

    private func slider(_ value: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) -> some View {
        VolumeSlider(
            value: value,
            trackStyle: trackStyle,
            fillTint: fillTint,
            fillGradient: fillGradient,
            onEditingChanged: onEditingChanged
        )
    }
}
#endif
