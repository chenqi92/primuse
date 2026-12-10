#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVSourceServerSearchMenuItem: View {
    let sourceID: String
    let rawSourceType: String

    @AppStorage(ServerSearchFeatureSettings.enabledKey)
    private var globalEnabled = false
    @AppStorage(ServerSearchFeatureSettings.sourceOverridesKey)
    private var overridesRawValue = ""

    var body: some View {
        if let type = MusicSourceType(rawValue: rawSourceType),
           ServerSearchAvailabilityPolicy.supportsServerSearch(type) {
            let isOn = ServerSearchFeatureSettings.isSourceEnabled(
                sourceID: sourceID,
                globalEnabled: globalEnabled,
                overridesRawValue: overridesRawValue
            )
            Button {
                overridesRawValue = ServerSearchFeatureSettings.updatedOverrides(
                    setting: !isOn,
                    for: sourceID,
                    in: overridesRawValue
                )
            } label: {
                Label(
                    String(localized: "source_server_search_toggle"),
                    systemImage: isOn ? "checkmark.circle.fill" : "magnifyingglass"
                )
            }
        }
    }
}
#endif
