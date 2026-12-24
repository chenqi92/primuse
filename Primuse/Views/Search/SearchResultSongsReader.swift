import PrimuseKit
import SwiftUI

/// 专辑、艺人搜索结果的「播放」「⋯」要的那一组歌,在主线程外读(`CatalogSongsReader`),目录变了再读,读到之前按钮
/// 先不能点。歌单、文件夹的按钮见 `SearchPlaylistButtons`、`SearchFolderButtons`。
///
/// 以前每张卡片在 body 里同步读一遍:一屏八张专辑卡加几行艺人,目录的读连接被整库计算占着时主线程排在后面,
/// 等过看门狗的时限就被杀(PM-NTWKF2,80 万首的设备在曲库升级中)。
struct SearchResultSongsReader<Content: View>: View {
    let target: SearchResultActionTarget
    @ViewBuilder let content: ([Song]) -> Content

    var body: some View {
        switch target {
        case .album(let id): CatalogSongsReader(group: .album(id), content: content)
        case .artist(let id): CatalogSongsReader(group: .artist(id), content: content)
        case .collection: content([])
        }
    }
}

struct SearchResultButtons: View {
    let target: SearchResultActionTarget
    let count: Int
    let canPlay: Bool
    let allLiked: Bool
    let play: () -> Void
    let like: () -> Void
    let add: () -> Void
    let insert: () -> Void
    let append: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button(action: play) {
                Image(systemName: "play.fill").frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .disabled(!canPlay)
            .accessibilityLabel(Text("play_all"))
            .help(Text("play_all"))
            menu
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
    }

    private var menu: some View {
        Menu {
            if case .album = target {
                Button { play() } label: {
                    Label("play_all", systemImage: "play.fill")
                }
                .disabled(!canPlay)
                Divider()
            }
            Button {
                PMHaptics.likeToggled(isLiked: true)
                like()
            } label: {
                Label(String(format: String(localized: allLiked ? "search_all_songs_liked_format" : "search_like_all_songs_format"), count),
                      systemImage: LikeSymbolStyle.current.symbol(isLiked: allLiked))
            }
            .disabled(allLiked)
            Button(action: add) {
                Label("add_to_playlist", systemImage: "text.badge.plus")
            }
            Button(action: insert) {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button(action: append) {
                Label("add_to_queue", systemImage: "text.badge.plus")
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(count == 0)
        .accessibilityLabel(Text("a11y_more_actions"))
        .accessibilityIdentifier(target.moreMenuAccessibilityIdentifier)
    }
}

struct SearchFolderButtons: View {
    let result: SearchCollectionResult
    let folder: SearchFolderSelection
    let onPlay: () -> Void
    let add: (BatchAddToPlaylistSheet.FolderBatch) -> Void
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @State private var status = SearchFolderSelection.Status()

    private struct Revision: Hashable {
        let folder: SearchFolderSelection
        let songs: Int
        let membership: UInt64
    }

    var body: some View {
        let liked = library.likedSongIDSnapshot()
        let revision = Revision(folder: folder, songs: library.visibleSongCollectionRevision,
                                membership: library.playlistMembershipRevision)
        SearchResultButtons(
            target: .collection(result), count: folder.count, canPlay: status.canPlay, allLiked: status.allLiked,
            play: { onPlay(); perform { await player.play(queueIDs: $0) } },
            like: { perform { library.likeSongs($0) } },
            add: { perform { add(.init(sourceID: folder.nodeID.sourceID, ids: $0)) } },
            insert: { perform { _ = await player.insertNextInQueue(queueIDs: $0) } },
            append: { perform { await player.appendToQueue(queueIDs: $0) } }
        )
        .task(id: revision) {
            let next: SearchFolderSelection.Status? = await library.untilTheCatalogAnswers {
                guard let lookup = library.lookupOutsideTheModel else { return nil }
                let worker = Task.detached(priority: .utility) { [folder] in
                    folder.status(liked: liked) { id in (try? lookup.song(id: id))?.isPlayable == true }
                }
                return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            }
            if let next, !Task.isCancelled { status = next }
        }
    }

    private func perform(_ operation: @escaping @MainActor ([String]) async -> Void) {
        Task {
            let ids = await folder.resolve()
            if !ids.isEmpty { await operation(ids) }
        }
    }
}

/// 搜到的歌单(含智能歌单)那一行的「播放」「⋯」:能不能放、是不是都喜欢了不在界面里数,点了才取整组歌。
/// 以前这一行在 body 里把整张歌单的歌都取出来,几张大歌单就是几万次按 id 读,智能歌单命中得多时还要重扫整库,
/// 搜索页一出结果就点不动。
struct SearchPlaylistButtons: View {
    let result: SearchCollectionResult
    let count: Int
    let onPlay: () -> Void
    let add: ([Song]) -> Void
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @State private var status = SearchFolderSelection.Status()

    private struct Revision: Hashable {
        let target: SearchCollectionResult.Target
        let count: Int
        let songs: Int
        let membership: UInt64
    }

    var body: some View {
        let liked = library.likedSongIDSnapshot()
        let smart = result.smartPlaylist(in: library)
        // 智能歌单有没有能放的,后台匹配时一起数好了。
        let summary = smart.flatMap { SmartPlaylistEngine.summary($0, in: library, history: .shared) }
        let revision = Revision(target: result.target, count: count, songs: library.visibleSongCollectionRevision,
                                membership: library.playlistMembershipRevision)
        SearchResultButtons(
            target: .collection(result), count: count, canPlay: summary?.hasPlayable ?? status.canPlay, allLiked: status.allLiked,
            play: { onPlay(); perform { await player.play(queueIDs: $0) } },
            like: { performWithSongs { library.likeSongs($0.map(\.id)) } },
            add: { performWithSongs { add($0) } },
            insert: { perform { _ = await player.insertNextInQueue(queueIDs: $0) } },
            append: { perform { await player.appendToQueue(queueIDs: $0) } }
        )
        .task(id: revision) {
            if let smart {
                let card = SmartPlaylistEngine.currentMatchCard(smart, in: library, history: .shared)
                status = .init(allLiked: card.count > 0 && card.isComplete && card.songIDs.allSatisfy(liked.contains))
                return
            }
            let next: SearchFolderSelection.Status? = await library.untilTheCatalogAnswers {
                guard let ids = await result.resolvedSongIDs(in: library),
                      let lookup = library.lookupOutsideTheModel else { return nil }
                let disabled = library.disabledPlaybackSourceIDs
                let worker = Task.detached(priority: .utility) {
                    SearchFolderSelection.status(of: ids, liked: liked) { id in
                        guard let song = try? lookup.song(id: id), !disabled.contains(song.sourceID) else { return nil }
                        return song
                    }
                }
                return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            }
            if let next, !Task.isCancelled { status = next }
        }
    }

    /// 播放、插播、加入队列只交 id,筛能放的、物化第一窗都在后台。
    private func perform(_ operation: @escaping @MainActor ([String]) async -> Void) {
        Task {
            guard let ids = await result.resolvedSongIDs(in: library) else { return LibraryReadFailureNotice.show() }
            if !ids.isEmpty { await operation(ids) }
        }
    }

    /// 喜欢、加进歌单只算看得见的歌。
    private func performWithSongs(_ operation: @escaping @MainActor ([Song]) -> Void) {
        Task {
            guard let ids = await result.resolvedSongIDs(in: library),
                  let songs = await library.everyVisibleSongOffTheMain(ids: ids) else { return LibraryReadFailureNotice.show() }
            if !songs.isEmpty { operation(songs) }
        }
    }
}

extension SearchFolderSelection {
    struct Status: Equatable, Sendable {
        var canPlay = false
        var allLiked = false
    }

    /// 一组歌里有没有能放的、是不是都喜欢了:两样都看出来就停。`song` 对看不见的歌(停用的源、已不在曲库里)给 nil,不算。
    nonisolated static func status(of ids: [String], liked: Set<String>, song lookup: (String) -> Song?) -> Status {
        var status = Status(canPlay: false, allLiked: !ids.isEmpty)
        for id in ids {
            if Task.isCancelled { break }
            let isLiked = liked.contains(id)
            if status.canPlay, isLiked || !status.allLiked { continue }
            guard let song = lookup(id) else { continue }
            if song.isPlayable { status.canPlay = true }
            if !isLiked { status.allLiked = false }
            if status.canPlay, !status.allLiked { break }
        }
        return status
    }

    /// 找到可播放的歌和未喜欢的歌即可停。目录的数量已有索引,这两个判断不需要物化所有歌曲。
    nonisolated func status(liked: Set<String>, isPlayable: (String) -> Bool) -> Status {
        var status = Status(canPlay: false, allLiked: count > 0 && liked.count >= count)
        _ = index.firstSongIDs(in: nodeID, limit: 1, where: { id in
            if !status.canPlay { status.canPlay = isPlayable(id) }
            if status.allLiked && !liked.contains(id) { status.allLiked = false }
            return status.canPlay && !status.allLiked
        }, isCancelled: { Task.isCancelled })
        return status
    }
}
