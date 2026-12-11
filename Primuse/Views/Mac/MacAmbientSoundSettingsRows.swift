import PrimuseKit
import SwiftUI

#if os(macOS)
/// Mac 设置里「单独归类环境音」那一行,和下面一行「自动归为环境音」的规则(右边「编辑」打开编辑器)。
struct MacAmbientSoundSettingsRows: View {
    @State private var showsRules = false

    var body: some View {
        let store = SpokenWordStore.shared
        MacSTRow(
            String(localized: "ambient_separate_setting_title"),
            help: String(localized: "ambient_separate_setting_description")
        ) {
            MacSTToggle(isOn: Binding(
                snapshot: store.separatesAmbient,
                set: { store.setSeparatesAmbient($0) }
            ))
        }
        .settingsAnchor("library.separatesAmbient")
        MacSTRow(
            String(localized: "ambient_rules_title"),
            hint: hint(store),
            help: String(localized: "ambient_rules_description")
        ) {
            MacSTButton(title: String(localized: "edit")) { showsRules = true }
        }
        .settingsAnchor("library.ambientRules")
        .sheet(isPresented: $showsRules) {
            AmbientSoundRulesEditorView()
        }
    }

    private func hint(_ store: SpokenWordStore) -> String {
        let summary = AmbientSoundSettingsSection.summary(store.ambientRules)
        guard !store.separatesAmbient, !store.ambientRules.groups.isEmpty else { return summary }
        return summary + " · " + String(localized: "ambient_rules_inactive")
    }
}
#endif
