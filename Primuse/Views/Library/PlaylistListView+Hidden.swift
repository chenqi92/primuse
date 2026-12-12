import SwiftUI
import PrimuseKit

/// 歌单页的「隐藏」(#589)。藏起来的歌单、智能歌单与分组不在主列表里列,主列表最下面一行「已隐藏的歌单」点进去是
/// 同一个 `PlaylistListView`,只列藏起来的那些(怎么分见 `PlaylistVisibility.pageSections`):iPhone / iPad 推进一页,
/// Mac 在同一页里切过去,页头有返回。筛选框只筛这一页列出来的:主列表搜不到藏起来的,隐藏页里搜得到。
/// 「隐藏」「取消隐藏」在长按 / 右键菜单(`PlaylistHideButton`)和多选栏里;隐藏页里没有新建、排序、多选。
extension PlaylistListView {
    init(showsHiddenPlaylists: Bool) {
        self.init()
        self.showsHiddenPlaylists = showsHiddenPlaylists
    }

    /// 这一页列的是藏起来的那些。
    var isHiddenScope: Bool {
        showsHiddenPlaylists || showsHiddenInPlace
    }

    var playlistVisibility: PlaylistVisibility {
        PlaylistHiddenState.shared.visibility
    }

    /// 主列表(多选、全选)里的普通歌单与智能歌单:本身和所在分组都没藏的。
    var visiblePlaylists: [Playlist] {
        playlistVisibility.visible(playlists, grouping: grouping)
    }

    var visibleSmartPlaylists: [SmartPlaylist] {
        playlistVisibility.visible(smartPlaylists, grouping: grouping)
    }

    /// 「移到分组」里列的分组:主列表里不列藏起来的;隐藏页里全列,移到没藏的分组就回到主列表。
    var movableGroups: [PlaylistGrouping.Group] {
        guard !isHiddenScope else { return grouping.groups }
        return grouping.groups.filter { !playlistVisibility.isGroupHidden($0.id) }
    }

    /// 未分组那一节的标题:有(没藏的)分组时叫「未分组」,只有智能歌单和歌单时叫「歌单」,只有歌单时不写;
    /// 隐藏页里那一节是本身藏起来的歌单,叫「歌单」。
    var ungroupedSectionTitle: LocalizedStringKey? {
        if !isHiddenScope, !movableGroups.isEmpty { return "playlist_group_ungrouped" }
        return isHiddenScope || !smartPlaylists.isEmpty ? "playlists_section" : nil
    }

    var selectedReferences: [String] {
        selectedPlaylistIDs.map { PlaylistGrouping.reference(id: $0) }
            + selectedSmartPlaylistIDs.map { PlaylistGrouping.reference(id: $0, smart: true) }
    }

    /// 多选栏里的「隐藏」:选中的一起藏起来,退出多选。栏里本来就挤,只放图标。
    var hideSelectionButton: some View {
        Button {
            PlaylistHiddenState.shared.setHidden(true, selectedReferences)
            playlistSelection = []
            isManagingPlaylists = false
        } label: {
            Label("playlist_hide", systemImage: "eye.slash")
                .labelStyle(.iconOnly)
        }
        .help(Text("playlist_hide"))
        .disabled(playlistSelection.isEmpty)
    }

    /// 「已隐藏的歌单」那一行上的数(不看筛选框和离线筛选)。
    private var hiddenEntryCount: Int {
        playlistVisibility.pageSections(
            playlists: playlists, smartPlaylists: smartPlaylists, grouping: grouping, hiddenPage: true
        ).entryCount
    }

    /// 主列表那一行在不在:一张都没藏、在筛选、排序或多选时不在。
    private var showsHiddenPlaylistsEntry: Bool {
        !isHiddenScope && findQuery == nil && !isOrderingPlaylists && !isManagingPlaylists
    }

    private func hiddenPlaylistsLabel(_ count: Int) -> some View {
        HStack(spacing: 8) {
            Label("playlist_hidden_title", systemImage: "eye.slash")
            Spacer(minLength: 8)
            Text(verbatim: count.formatted())
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// iPhone / iPad 主列表最下面那一节:点进去推出「已隐藏的歌单」。Mac 的那一行见 `macHiddenPlaylistsRow`。
    @ViewBuilder
    var hiddenPlaylistsSection: some View {
        #if os(iOS)
        let count = showsHiddenPlaylistsEntry ? hiddenEntryCount : 0
        if count > 0 {
            Section {
                NavigationLink {
                    PlaylistListView(showsHiddenPlaylists: true)
                        .navigationTitle("playlist_hidden_title")
                        .minimalNavigationDetail()
                } label: {
                    hiddenPlaylistsLabel(count)
                }
                .accessibilityIdentifier("playlists.hidden")
            }
        }
        #endif
    }

    /// 这一页一项都没列出来时:在筛选就是「没有结果」,隐藏页里是「没有隐藏的歌单」。
    @ViewBuilder
    func pageEmptyOverlay(isEmpty: Bool) -> some View {
        if isEmpty, findQuery != nil {
            ContentUnavailableView.search(text: findText)
        } else if isEmpty, isHiddenScope {
            ContentUnavailableView("playlist_hidden_empty", systemImage: "eye.slash")
        }
    }

    #if os(macOS)
    @ViewBuilder
    var macPageHeader: some View {
        if isHiddenScope {
            macHiddenPlaylistsHeader
        } else {
            macPlaylistsHeader
        }
    }

    /// Mac 歌单页最下面那一行:点一下在同一页里切到「已隐藏的歌单」。
    @ViewBuilder
    var macHiddenPlaylistsRow: some View {
        let count = showsHiddenPlaylistsEntry ? hiddenEntryCount : 0
        if count > 0 {
            Button {
                findText = ""
                showsHiddenInPlace = true
            } label: {
                HStack(spacing: 8) {
                    hiddenPlaylistsLabel(count)
                    Image(systemName: "chevron.forward")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .accessibilityIdentifier("playlists.hidden")
        }
    }

    /// 「已隐藏的歌单」的页头:标题、筛选框,右边是返回(标题栏的返回、⌘[ 也走它)。
    private var macHiddenPlaylistsHeader: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("tab_playlists")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                Text("playlist_hidden_title")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.5)
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            MacLibraryFindField(text: $findText, prompt: "filter_playlists_placeholder", width: 180)
            MacNavigationBackButton(accessibilityIdentifier: "playlists.hidden.back") {
                findText = ""
                showsHiddenInPlace = false
            }
        }
    }
    #endif
}
