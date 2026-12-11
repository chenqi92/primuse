#if os(macOS)
import PrimuseKit
import SwiftUI

struct MacRadioVoiceControlSettingsRow: View {
    @AppStorage(NowPlayingRadioControlLayout.storageKey) private var layoutStorage = ""

    var body: some View {
        MacSTRow(String(localized: "radio_show_voice_boost_control")) {
            MacSTToggle(isOn: Binding(
                get: { NowPlayingRadioControlLayout.decode(layoutStorage).isShown(.voiceBoost) },
                set: { shown in
                    let layout = NowPlayingRadioControlLayout.decode(layoutStorage)
                    layoutStorage = layout.settingItem(.voiceBoost, shown: shown).encoded()
                }
            ))
        }
        .settingsAnchor("appearance.radioVoiceControl")
    }
}
#endif
