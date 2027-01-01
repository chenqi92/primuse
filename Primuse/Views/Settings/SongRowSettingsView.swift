#if os(iOS)
import PrimuseKit
import SwiftUI

/// 资料库设置里「行号」下面那几行,管歌曲行长什么样:横滑入队、多音乐源时的来源、极简模式列表里的音质标签、
/// 「不喜欢」标记、歌单页的 ⋯、⋯ 横排还是竖排,以及 ⋯ 菜单里放哪几项。和行号同在一节,找行的样子时一眼看得到。
/// 每一项各存各的(`SongRowPreferences`),没动过时和原来一样。
struct SongRowSettingsRows: View {
    @AppStorage(SongRowSwipePolicy.enabledKey) private var songRowSwipesEnabled = true
    @State private var showsMenuActions = false

    var body: some View {
        @Bindable var preferences = SongRowPreferences.shared
        Toggle("library_song_row_swipe_actions", isOn: $songRowSwipesEnabled)
            .settingsAnchor("library.songRowSwipeActions")
            .accessibilityIdentifier("library.songRowSwipeActions")

        Toggle("library_song_row_show_source", isOn: $preferences.showsSourceBadge)
        .settingsAnchor("library.songRowShowsSource")
        .accessibilityIdentifier("library.songRowShowsSource")

        Picker(selection: $preferences.qualityBadgeContent) {
            ForEach(AudioQualityBadgeContent.allCases, id: \.self) { content in
                Text(LocalizedStringKey(content.titleKey)).tag(content)
            }
        } label: {
            SettingsInfoLabel("library_song_row_quality_badge") {
                Text("library_song_row_quality_badge_help")
            }
        }
        .pickerStyle(.menu)
        .settingsAnchor("library.songRowQualityBadge")
        .accessibilityIdentifier("library.songRowQualityBadge")

        Toggle("library_song_row_show_dislike_icon", isOn: $preferences.showsDislikeMarker)
        .settingsAnchor("library.songRowShowsDislikeIcon")
        .accessibilityIdentifier("library.songRowShowsDislikeIcon")

        Toggle("library_song_row_show_album_name", isOn: $preferences.showsAlbumName)
        .settingsAnchor("library.songRowShowsAlbumName")
        .accessibilityIdentifier("library.songRowShowsAlbumName")

        Toggle("library_song_row_show_more_button", isOn: $preferences.showsActionButton)
        .settingsAnchor("library.songRowShowsMoreButton")
        .accessibilityIdentifier("library.songRowShowsMoreButton")

        Toggle("library_song_row_playlist_more_button", isOn: $preferences.showsActionButtonInPlaylists)
        .settingsAnchor("library.songRowPlaylistMoreButton")
        .accessibilityIdentifier("library.songRowPlaylistMoreButton")

        Picker("library_song_row_more_button_style", selection: $preferences.actionButtonAxis) {
            ForEach(SongRowActionButtonAxis.allCases) { axis in
                Text(axis.titleKey).tag(axis)
            }
        }
        .pickerStyle(.menu)
        .settingsAnchor("library.songRowMoreButtonStyle")
        .accessibilityIdentifier("library.songRowMoreButtonStyle")

        menuActionsRow(hiddenCount: preferences.hiddenMenuActions.knownCount)
    }

    /// 和「环境音规则」那一行一样:点开一张单独的表,右边写着收起了几项。
    private func menuActionsRow(hiddenCount: Int) -> some View {
        Button {
            showsMenuActions = true
        } label: {
            HStack(spacing: 8) {
                Text("library_song_row_menu_actions")
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if hiddenCount > 0 {
                    Text(verbatim: String(
                        format: String(localized: "library_song_row_menu_actions_hidden_format"),
                        hiddenCount
                    ))
                    .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsAnchor("library.songRowMenuActions")
        .accessibilityIdentifier("library.songRowMenuActions")
        .sheet(isPresented: $showsMenuActions) {
            SongRowMenuActionsSettingsView()
        }
    }
}

/// 「⋯ 菜单里的操作」:一项一个开关,名字和图标与菜单里那一项相同。关掉的只从歌曲行尾部的 ⋯ 里拿掉,
/// 长按歌曲时照样都在;基本操作(入队、加入歌单、分享、喜欢、歌曲信息、删除这些)不在表里,一直都在。
struct SongRowMenuActionsSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let preferences = SongRowPreferences.shared
        NavigationStack {
            Form {
                Section {
                    ForEach(SongRowMenuAction.allCases) { action in
                        Toggle(isOn: Binding(
                            get: { preferences.showsMenuAction(action) },
                            set: { preferences.setMenuAction(action, shown: $0) }
                        )) {
                            Label(action.settingsTitle, systemImage: action.settingsSymbol)
                        }
                        .accessibilityIdentifier("library.songRowMenuAction.\(String(describing: action))")
                    }
                }
            }
            .navigationTitle("library_song_row_menu_actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
    }
}

private extension SongRowActionButtonAxis {
    var titleKey: LocalizedStringKey {
        switch self {
        case .horizontal: "library_song_row_more_button_horizontal"
        case .vertical: "library_song_row_more_button_vertical"
        }
    }
}

@MainActor
private extension SongRowMenuAction {
    /// 和单曲菜单里那一项同名,沿用菜单的文案。
    var settingsTitle: String {
        switch self {
        case .edit: String(localized: "edit")
        case .radio: String(localized: "start_song_radio")
        case .similar: String(localized: "similar_songs")
        case .playbackRange: String(localized: "playback_range_title")
        case .clipExport: SongPlaybackRangeEditor.clipMenuTitle
        case .shuffleLink: String(localized: "shuffle_link_menu")
        case .offlineDownload: String(localized: "offline_download")
        case .goToAlbum: String(localized: "go_to_album")
        }
    }

    var settingsSymbol: String {
        switch self {
        case .edit: "pencil"
        case .radio: "dot.radiowaves.left.and.right"
        case .similar: "sparkles"
        case .playbackRange: SongPlaybackRangeMenuItems.playbackRangeSymbol
        case .clipExport: SongPlaybackRangeEditor.clipSymbol
        case .shuffleLink: "link"
        case .offlineDownload: "arrow.down.circle"
        case .goToAlbum: "square.stack"
        }
    }
}
#endif
