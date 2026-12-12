import PrimuseKit
import SwiftUI

/// 伴唱(#377)子菜单里的几项:开关、原唱留多少,以及此刻为什么还是原唱(高保真直通给一键切到音效输出,
/// 失败了给重试)。「更多」里的「伴唱」子菜单和播放页上那颗伴唱键长按弹出的菜单(#595)共用这一份。
/// 选一档原唱音量也就打开了伴唱。
struct KaraokeSingAlongMenuItems: View {
    @Environment(AudioPlayerService.self) private var player

    private var singAlong: KaraokeSingAlong { .shared }

    var body: some View {
        let phase = singAlong.menuPhase
        Toggle(isOn: Binding(
            get: { singAlong.isEnabled },
            set: { singAlong.setEnabled($0) }
        )) {
            Label(String(localized: "sing_along_title"), systemImage: KaraokeSingAlongText.symbol)
        }
        Picker(selection: Binding(
            get: { singAlong.level },
            set: { level in
                singAlong.setLevel(level)
                singAlong.setEnabled(true)
            }
        )) {
            ForEach(KaraokeSingAlongLevel.allCases, id: \.self) { level in
                Text(verbatim: KaraokeSingAlongText.levelTitle(level)).tag(level)
            }
        } label: {
            Text("sing_along_level_title")
        }
        .pickerStyle(.inline)
        let notes = KaraokeSingAlongText.notes(singAlong)
        let offersEffectsOutput = KaraokeSingAlongText.offersEffectsOutput(phase)
        let canRetry = KaraokeSingAlongText.canRetry(phase)
        if !notes.isEmpty || offersEffectsOutput || canRetry {
            Section {
                ForEach(notes, id: \.self) { note in
                    Text(verbatim: note)
                }
                if offersEffectsOutput {
                    Button {
                        player.playbackSettings.outputMode = .effects
                    } label: {
                        Label(String(localized: "karaoke_use_effects_output"), systemImage: "slider.horizontal.3")
                    }
                }
                if canRetry {
                    Button {
                        singAlong.retry()
                    } label: {
                        Label(String(localized: "karaoke_ai_retry"), systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }
}
