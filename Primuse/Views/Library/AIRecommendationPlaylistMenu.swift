import PrimuseKit
import SwiftUI

/// 智能推荐的一组存成歌单、或加进已有歌单(资料库「智能推荐」页的卡片、首页「为你推荐」的标题旁)。
/// 推荐一次要等一阵,换个场景、刷新一下就没了;存下来就不浪费。
/// - 「保存为歌单…」:弹框里先填好这一组的名字(场景名、选歌方向名),可以改,保存就新建一张歌单放进这些歌。
/// - 「加入歌单…」:同多选的「加入歌单」那一页,选已有的歌单(或现取名新建一张)。
/// 只放曲库里有的歌(`AIRecommendationPlaylistDraft.memberIDs`);歌在点下去的那一刻才取,建菜单时不读。
struct AIRecommendationPlaylistMenu<MenuLabel: View>: View {
    /// 这一组的标题,做新歌单的默认名。
    let groupTitle: String
    let songs: () -> [Song]
    @ViewBuilder let label: () -> MenuLabel

    @Environment(MusicLibrary.self) private var library
    @State private var isNaming = false
    @State private var name = ""
    @State private var pendingIDs: [String] = [] // crash-pattern: allow song-id-collection-property bounded one recommendation group (at most 30 songs) being saved
    @State private var addition: BatchSongSelection?

    var body: some View {
        menuControl
        // 推荐页、首页都是跟着滚动的内容:悬停提示走 `pmScrollingHelp`(macOS 15 上不登记提示区域,#380)。
        .pmScrollingHelp(Text("save_as_playlist"))
        .accessibilityLabel(Text("save_as_playlist"))
        .alert("new_playlist", isPresented: $isNaming) {
            TextField("playlist_name", text: $name)
            Button("save", action: save)
                .disabled(AIRecommendationPlaylistDraft.playlistName(name) == nil)
            Button("cancel", role: .cancel) { pendingIDs = [] }
        }
        .sheet(item: $addition) { batch in
            BatchAddToPlaylistSheet(songs: batch.songs)
        }
    }

    @ViewBuilder
    private var menuControl: some View {
        #if os(macOS)
        if PMScrollingControls.usesButtons {
            systemMenu
        } else {
            PMScrollingButton {
                PMScrollingPopupMenu.popUp([
                    PMScrollingMenuItem(
                        title: String(localized: "save_as_playlist"),
                        systemSymbolName: "music.note.list",
                        action: beginSaving
                    ),
                    PMScrollingMenuItem(
                        title: String(localized: "add_to_playlist_ellipsis"),
                        systemSymbolName: "text.badge.plus",
                        action: beginAdding
                    ),
                ])
            } label: {
                label()
            }
            .fixedSize()
        }
        #else
        systemMenu
        #endif
    }

    private var systemMenu: some View {
        Menu {
            Button(action: beginSaving) {
                Label("save_as_playlist", systemImage: "music.note.list")
            }
            Button(action: beginAdding) {
                Label("add_to_playlist_ellipsis", systemImage: "text.badge.plus")
            }
        } label: {
            label()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    /// 曲库里有的那几首,按推荐的先后。
    private func librarySongs() -> [Song] {
        let candidates = songs()
        let kept = AIRecommendationPlaylistDraft.memberIDs(candidates.map(\.id)) { library.containsVisibleSong(id: $0) }.ids
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return kept.compactMap { byID[$0] }
    }

    private func beginSaving() {
        pendingIDs = librarySongs().map(\.id)
        guard !pendingIDs.isEmpty else { return }
        name = AIRecommendationPlaylistDraft.suggestedName(
            groupTitle: groupTitle, fallback: String(localized: "home_for_you_title")
        )
        isNaming = true
    }

    private func beginAdding() {
        let songs = librarySongs()
        guard !songs.isEmpty else { return }
        addition = BatchSongSelection(songs: songs)
    }

    private func save() {
        guard let playlistName = AIRecommendationPlaylistDraft.playlistName(name), !pendingIDs.isEmpty else { return }
        let ids = pendingIDs
        pendingIDs = []
        let playlist = library.createPlaylist(name: playlistName)
        library.add(songIDs: ids, toPlaylist: playlist.id)
        PMToastPresenter.shared.show(PMToastItem(
            key: "aiRecommendation.savedPlaylist",
            message: String(format: String(localized: "ai_recommendation_saved_playlist_format"), playlistName, ids.count),
            systemImage: "music.note.list"
        ))
    }
}

/// 这颗键在各处的样子,跟着所在位置的那一排键走。
struct AIRecommendationPlaylistMenuIcon: View {
    enum Style {
        /// 资料库推荐页卡片上:白色图标压在封面取色上,同卡片里的随机、刷新键。
        case mixCard
        /// Mac 推荐侧边面板的标题行:24 点的玻璃圆键,同旁边的设置、关闭键。
        case panel
        /// 首页「为你推荐」标题行的末尾:强调色图标。
        case sectionHeader
    }

    let style: Style
    private let systemImage = "text.badge.plus"

    var body: some View {
        switch style {
        case .mixCard:
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.white.opacity(0.2), in: Circle())
                .contentShape(Circle())
        case .panel:
            #if os(macOS)
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PMColor.textMuted)
                .frame(width: 24, height: 24)
                .background(PMColor.glassBtn, in: .circle)
                .contentShape(Circle())
            #else
            Image(systemName: systemImage)
            #endif
        case .sectionHeader:
            #if os(macOS)
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PMColor.brand)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            #else
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
            #endif
        }
    }
}

extension AIRecommendationPlaylistMenu where MenuLabel == AIRecommendationPlaylistMenuIcon {
    init(groupTitle: String, style: AIRecommendationPlaylistMenuIcon.Style, songs: @escaping () -> [Song]) {
        self.init(groupTitle: groupTitle, songs: songs) { AIRecommendationPlaylistMenuIcon(style: style) }
    }
}
