import SwiftUI
import PrimuseKit

/// 源设置（源概览页）里的单源「服务器在线搜索」开关。
/// 开启后，在搜索页可直接向该服务器发起实时在线搜索并流式播放未入库曲目。
struct SourceServerSearchControl: View {
    let source: MusicSource

    @AppStorage(ServerSearchFeatureSettings.enabledKey)
    private var globalEnabled = false
    @AppStorage(ServerSearchFeatureSettings.sourceOverridesKey)
    private var overridesRawValue = ""

    private var isOnBinding: Binding<Bool> {
        Binding(
            get: {
                ServerSearchFeatureSettings.isSourceEnabled(
                    sourceID: source.id,
                    globalEnabled: globalEnabled,
                    overridesRawValue: overridesRawValue
                )
            },
            set: { enabled in
                overridesRawValue = ServerSearchFeatureSettings.updatedOverrides(
                    setting: enabled,
                    for: source.id,
                    in: overridesRawValue
                )
            }
        )
    }

    var body: some View {
        Toggle(isOn: isOnBinding) {
            SettingsInfoLabel("source_server_search_toggle") {
                Text("source_server_search_description")
            }
        }
        .disabled(!source.isEnabled)
    }
}
