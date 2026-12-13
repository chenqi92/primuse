import SwiftUI
import PrimuseKit

/// 专辑补全补上、资料库里没有的那一首(按 Apple Music 目录或服务器专辑现取的)在歌曲行里的画法。
/// 行和资料库里同专辑的歌一个样子:封面借资料库那首(`AlbumCompletionDisplayPolicy.artworkSong`),
/// 出处照多音乐源时的来源标写在副标题末尾(由调用方放进 `RowContext`);菜单只有不动曲库的几项。
struct CatalogOnlySongRowPresentation: Equatable {
    /// 行上封面画的那一首。
    let artworkSong: Song
}

extension SongRowView {
    /// 把这一行标成资料库外补上的那一首(见 `CatalogOnlySongRowPresentation`)。
    func catalogOnly(_ presentation: CatalogOnlySongRowPresentation) -> SongRowView {
        var row = self
        row.catalogOnlyPresentation = presentation
        return row
    }

    /// 行上封面取的那一首:资料库外的那首用借来的,其余就是自己。
    var artworkSource: Song { catalogOnlyPresentation?.artworkSong ?? song }

    /// 长按菜单和尾部 ⋯ 共用这一份。资料库外的那首没有可整理的曲库条目(编辑标签、删除、加进歌单这些都没有对象),
    /// 只给入队和复制歌名。
    @ViewBuilder
    func songActionMenuContent(
        entryPoint: SingleSongScrapeEntryPoint,
        offline: OfflineAudioCacheSnapshot
    ) -> some View {
        if catalogOnlyPresentation != nil {
            CatalogOnlySongMenuItems(song: song)
        } else {
            librarySongActionMenuContent(entryPoint: entryPoint, offline: offline)
        }
    }
}

/// 资料库外那一首的菜单项,图标和回执与资料库那几首的菜单相同。
private struct CatalogOnlySongMenuItems: View {
    @Environment(AudioPlayerService.self) private var player
    let song: Song

    var body: some View {
        Section {
            Button {
                player.insertNextInQueue([song])
                QueueReceipt.announce(.next, systemImage: "text.line.first.and.arrowtriangle.forward")
            } label: {
                Label(String(localized: "insert_next"), systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(!song.isPlayable)

            Button {
                player.appendToQueue([song])
                QueueReceipt.announce(.last, systemImage: "text.line.last.and.arrowtriangle.forward")
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.append")
            }
            .disabled(!song.isPlayable)
        }

        Section {
            SongCopyTitleButton(song: song)
        }
    }
}
