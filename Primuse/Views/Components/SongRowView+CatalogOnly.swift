import SwiftUI
import PrimuseKit

/// 专辑补全补上、资料库里没有的那一首(按 Apple Music 目录或服务器专辑现取的)在歌曲行里的画法。
/// 行和资料库里同专辑的歌一个样子:封面借资料库那首(`AlbumCompletionDisplayPolicy.artworkSong`),
/// 出处照多音乐源时的来源标写在副标题末尾(由调用方放进 `RowContext`);菜单只有不用曲库条目也做得到的几项。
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
    /// 只给入队、服务器收得下时的喜欢,和复制歌名。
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

            ServerSongLikeMenuItem(song: song)
        }

        Section {
            SongCopyTitleButton(song: song)
        }
    }
}

/// 不在资料库里的服务器歌曲(搜索结果、服务器专辑补上的那几首)菜单里的「喜欢 / 取消喜欢」(#640)。
/// 单独成一个视图:菜单打开时才读喜欢状态,建行时不读,点过之后也只重画这一项。
struct ServerSongLikeMenuItem: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song

    var body: some View {
        if let isLiked = ServerSongLike.state(of: song, library: library) {
            Button {
                Task { await ServerSongLike.set(!isLiked, song: song, library: library) }
            } label: {
                Label(
                    String(localized: isLiked ? "a11y_unlike" : "a11y_like"),
                    systemImage: LikeSymbolStyle.current.symbol(isLiked: isLiked)
                )
            }
        }
    }
}

/// 菜单里给一首不在资料库里的服务器歌曲点喜欢。和播放页的红心走同一条路:发给给出这首歌的那台服务器,
/// 服务器收下了才亮。
@MainActor
enum ServerSongLike {
    static let toastKey = "serverSong.like"

    /// 菜单里列「取消喜欢」(true)还是「喜欢」(false)。nil 表示这个来源收不下不在资料库里的歌
    /// (Jellyfin、Plex、Apple Music 目录歌等),和这些行上别的做不到的操作一样不列。
    static func state(of song: Song, library: MusicLibrary) -> Bool? {
        guard let source = library.searchSources?.source(id: song.sourceID),
              SubsonicSearchFavorites.itemID(for: song, in: source) != nil else { return nil }
        return NowPlayingLibraryActions.isLiked(song, library: library)
    }

    /// 每点一次各用一份 `NowPlayingLibraryActions`,连着给几首点喜欢不会互相挡住。
    /// 菜单一收就什么都看不到了,服务器收下还是没收下都在底部说一句。
    @discardableResult
    static func set(
        _ desired: Bool, song: Song, library: MusicLibrary,
        actions: NowPlayingLibraryActions = NowPlayingLibraryActions(),
        toasts: PMToastPresenter = .shared
    ) async -> Bool {
        if let sources = library.searchSources { library.searchFavorites.register([song], sources: sources) }
        if await actions.perform(.like(desired), song: song, library: library) {
            PMHaptics.likeToggled(isLiked: desired)
            toasts.show(PMToastItem(
                key: toastKey,
                message: String(localized: desired ? "server_song_liked" : "server_song_unliked"),
                systemImage: desired ? LikeSymbolStyle.current.filled : LikeSymbolStyle.current.slash,
                duration: 1.8
            ))
            return true
        }
        // 没有原因的不说:同一首上一下还没有结果时又点了一下,或者途中换了账号。
        guard let reason = actions.failureMessage else { return false }
        toasts.show(PMToastItem(
            key: toastKey,
            message: String(
                format: String(localized: desired ? "server_song_like_failed_format" : "server_song_unlike_failed_format"),
                song.title, reason
            ),
            systemImage: "exclamationmark.triangle.fill",
            tone: .error
        ))
        return false
    }
}
