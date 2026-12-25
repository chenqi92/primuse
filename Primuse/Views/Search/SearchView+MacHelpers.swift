#if os(macOS)
import PrimuseKit
import SwiftUI

enum MacSearchResultFilter: Hashable {
    case all
    case songs
    case albums
    case artists
    case lyrics
    case appleMusic
    case serverSearch
}

/// macOS 搜索「全部」筛选胶囊总计数汇总，覆盖歌曲、专辑、AI 语义专辑、艺人、Apple Music、
/// 服务器搜索、歌单、文件夹、电台、有声书与环境音。
struct MacSearchTotalCountInputs: Equatable, Sendable {
    var songCount: Int
    var shelfAlbumCount: Int
    var semanticAlbumCount: Int
    var artistCount: Int
    var appleMusicCount: Int
    var serverSearchCount: Int
    var playlistCount: Int
    var folderCount: Int
    var radioCount: Int
    var spokenWordCount: Int
    var ambientCount: Int

    var total: Int {
        songCount
            + shelfAlbumCount
            + semanticAlbumCount
            + artistCount
            + appleMusicCount
            + serverSearchCount
            + playlistCount
            + folderCount
            + radioCount
            + spokenWordCount
            + ambientCount
    }
}

/// macOS 搜索歌曲行（普通结果 / 歌词引文卡 / AI 语义结果）统一右键单曲菜单，
/// 与外层 `SongSelectionAwareContextMenu` 配合支持多选批量操作与完整单曲操作。
struct MacSearchSongSingleContextMenu: View {
    let song: PrimuseKit.Song
    let selection: SongSelectionModel
    let onPlay: () -> Void
    let onShowInLibrary: () -> Void
    let onAddToPlaylist: (PrimuseKit.Song) -> Void
    let onMetadataAction: (PrimuseKit.Song, SongRowActionRequest.Action) -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let latest = library.song(id: song.id) ?? song
        let isLiked = library.isLiked(songID: latest.id)

        Section {
            Button(action: onPlay) {
                Label(String(localized: "play"), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.insertNextInQueue([latest])
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.appendToQueue([latest])
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)
        }

        Section {
            MacPlaylistQuickAddMenuContent(song: latest) {
                onAddToPlaylist(latest)
            }

            Button {
                PMHaptics.likeToggled(isLiked: !isLiked)
                library.toggleLiked(songID: latest.id)
            } label: {
                Label(
                    String(localized: isLiked ? "a11y_unlike" : "a11y_like"),
                    systemImage: LikeSymbolStyle.current.symbol(isLiked: isLiked)
                )
                .labelStyle(.titleAndIcon)
            }
        }

        Section {
            Button(action: onShowInLibrary) {
                Label("show_in_library", systemImage: "music.note.list")
                    .labelStyle(.titleAndIcon)
            }

            MacSongMetadataMenuItems(song: latest) { action in
                onMetadataAction(latest, action)
            }
        }

        Section {
            Button {
                selection.activate(seed: latest.id)
            } label: {
                Label("batch_select", systemImage: "checkmark.circle")
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

extension SearchView {
    func macSummaryTile(value: String, label: LocalizedStringKey, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.brand)
                // 三个图标高矮不一, 固定一格高, 三张卡上下对齐。
                .frame(height: 18, alignment: .leading)
            Text(verbatim: value)
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(PMColor.text)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(PMColor.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .pmCard(cornerRadius: 12)
    }

    func macSectionLabel(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
    }

    func macSectionLabelText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
    }

    func chipText(_ title: String, active: Bool) -> some View {
        Text(verbatim: title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(active ? .white : PMColor.textMuted)
            .padding(.horizontal, 12)
            .frame(height: MacControlTier.toolbar.height)
            .background(
                active ? AnyShapeStyle(PMColor.brand) : AnyShapeStyle(PMColor.glassBtn),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(active ? .clear : PMColor.cardBorder, lineWidth: 0.5)
            }
            // 只盯选中态: 芯片文案里嵌着实时计数, 结果流入时不能跟着动。
            .pmAnimation(.hover, value: active)
    }
}
#endif
