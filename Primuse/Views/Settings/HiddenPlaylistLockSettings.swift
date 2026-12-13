import SwiftUI

/// 设置 › 资料库里「查看隐藏的歌单要验证」(#589):默认打开,只存在这台设备上。关掉之前先过一次系统验证
/// (`PlaylistHiddenState.setRequiresAuthentication`),验证没过开关弹回去。Siri 改不了它:不在
/// `SettingsActionService.toggleIDs` 里。
#if os(iOS)
struct HiddenPlaylistLockSettingsSection: View {
    var body: some View {
        let state = PlaylistHiddenState.shared
        Section {
            Toggle(isOn: Binding(snapshot: state.requiresAuthentication, set: { HiddenPlaylistLockSettings.set($0) })) {
                SettingsInfoLabel("playlist_hidden_require_auth") {
                    Text("playlist_hidden_require_auth_description")
                }
            }
            .settingsAnchor("library.hiddenPlaylistsRequireAuth")
            .accessibilityIdentifier("library.hiddenPlaylistsRequireAuth")
        }
    }
}
#elseif os(macOS)
struct MacHiddenPlaylistLockSettingsRow: View {
    var body: some View {
        let state = PlaylistHiddenState.shared
        MacSTRow(
            String(localized: "playlist_hidden_require_auth"),
            help: String(localized: "playlist_hidden_require_auth_description")
        ) {
            MacSTToggle(isOn: Binding(snapshot: state.requiresAuthentication, set: { HiddenPlaylistLockSettings.set($0) }))
        }
        .settingsAnchor("library.hiddenPlaylistsRequireAuth")
        .accessibilityIdentifier("library.hiddenPlaylistsRequireAuth")
    }
}
#endif

enum HiddenPlaylistLockSettings {
    @MainActor
    static func set(_ enabled: Bool) {
        Task { @MainActor in
            _ = await PlaylistHiddenState.shared.setRequiresAuthentication(enabled)
        }
    }
}
