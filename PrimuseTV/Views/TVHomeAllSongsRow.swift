#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 首页「全部歌曲」一排(#742),在「首页栏目」里打开。打头是整库随机播放,中间是资料库「歌曲」页排在最前面的若干首,
/// 末尾进「歌曲」页。点其中一首就从它开始按「歌曲」页的先后往下放,和在那一页里点它一样。
///
/// 先后用的就是「歌曲」页那一份,读在主线程外;只有这一排打开、并且滚到附近时才去读。
struct TVHomeAllSongsRow: View {
    @Environment(TVStore.self) private var store
    /// 标题上面压一道细线,跟着首页的版式走。
    let rule: Bool
    /// 换页签回来时先摆上次读到的那几首。
    let memory: TVHomeBrowseMemory
    let focusBinding: FocusState<String?>.Binding
    let cardID: (String) -> String
    let openPlayer: () -> Void
    let openSongs: () -> Void

    @State private var leading: TVLeadingSongs?
    @State private var tapRead = TVTapRead()

    static let limit = 20
    /// 扫描时曲库一直在变,停下这么久才重排一次。
    private static let settleDelay: Duration = .seconds(2)

    var body: some View {
        let leading = leading ?? memory.allSongs
        let count = PMString("ext.tv.songsCount", leading?.total ?? store.libraryCounts.songs)
        TVRow(label: PMString("ext.tv.home.allSongs"), sub: count, rule: rule) {
            TVRadioTileCard(
                icon: "shuffle", title: PMString("ext.tv.home.shuffle"), subtitle: PMString("ext.tv.home.allSongs"),
                dashed: false, width: 240, focusBinding: focusBinding, focusID: cardID("shuffle")
            ) {
                tapRead.playAll(in: store, shuffled: true, started: openPlayer)
            }
            ForEach(leading?.songs ?? []) { song in
                TVSongCard(song: song, play: { play(song) })
                    .focused(focusBinding, equals: cardID(song.id))
            }
            TVRadioTileCard(
                icon: "square.grid.2x2", title: PMString("ext.tv.home.allSongs"), subtitle: count,
                dashed: false, width: 240, focusBinding: focusBinding, focusID: cardID("open"), action: openSongs
            )
        }
        .task(id: store.songBrowseRevision) { await load() }
    }

    private func play(_ song: TVSong) {
        Task { @MainActor in
            if await store.playFromSongsPage(song) { openPlayer() }
        }
    }

    /// 目录刚启动时还答不了,隔一会儿再问。
    private func load() async {
        if leading != nil {
            do { try await Task.sleep(for: Self.settleDelay) } catch { return }
        }
        var delay = Duration.milliseconds(300)
        while !Task.isCancelled {
            if let read = await store.leadingSongsOfSongsPage(limit: Self.limit) {
                guard !Task.isCancelled else { return }
                leading = read
                memory.allSongs = read
                return
            }
            do { try await Task.sleep(for: delay) } catch { return }
            delay = min(delay * 2, .seconds(4))
        }
    }
}

/// 「歌曲」页排在最前面的几首,和那一页一共有多少首。
struct TVLeadingSongs: Equatable {
    // crash-pattern: allow library-array-property 首页那一排的卡片,上界 20 首
    let songs: [TVSong]
    let total: Int
}

extension TVStore {
    /// nil 表示目录此刻答不了,不是曲库是空的。
    func leadingSongsOfSongsPage(limit: Int) async -> TVLeadingSongs? {
        await prepareSongBrowseLayout()
        guard let page = catalogSongPage, let host = library.catalogHost, host.revisions.isReadable,
              let ids = try? await host.reader.songIDs(
                  rowids: ContiguousArray(page.rowids.prefix(limit)), scope: .visibleMusic
              ),
              let songs = await library.visibleSongsOffTheMain(ids: ids, limit: limit) else { return nil }
        return TVLeadingSongs(songs: songs.map(songMapper.map), total: page.rowids.count)
    }
}
#endif
