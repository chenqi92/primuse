import PrimuseKit
import SwiftUI

/// 设置 › 资料库显示里「单独归类环境音」那一段:开关,和下面一行「自动归为环境音」的规则。
/// 开关关着时规则照旧留着,那一行写明不生效;点开编辑器里也能就地打开开关。
struct AmbientSoundSettingsSection: View {
    @State private var showsRules = false

    var body: some View {
        let store = SpokenWordStore.shared
        Section {
            Toggle(isOn: Binding(
                snapshot: store.separatesAmbient,
                set: { store.setSeparatesAmbient($0) }
            )) {
                SettingsInfoLabel("ambient_separate_setting_title") {
                    Text("ambient_separate_setting_description")
                }
            }
            .settingsAnchor("library.separatesAmbient")
            .accessibilityIdentifier("library.separatesAmbient")

            Button {
                showsRules = true
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ambient_rules_title")
                            .foregroundStyle(.primary)
                        if !store.separatesAmbient, !store.ambientRules.groups.isEmpty {
                            Text("ambient_rules_inactive")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: Self.summary(store.ambientRules))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .settingsAnchor("library.ambientRules")
            .accessibilityIdentifier("library.ambientRules")
            .sheet(isPresented: $showsRules) {
                AmbientSoundRulesEditorView()
            }
        }
    }

    /// 设置行右边那一小段:「未设置」或「N 条规则」。
    static func summary(_ rules: AmbientSoundRules) -> String {
        rules.groups.isEmpty
            ? String(localized: "ambient_rules_summary_none")
            : String(format: String(localized: "ambient_rules_summary_format"), rules.ruleCount)
    }
}
