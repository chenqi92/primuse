import PrimuseKit
import SwiftUI

/// 搜索结果的「播放」「⋯」要的那一组歌。调用方已经取好的歌单直接用;专辑、艺人的在主线程外读
/// (`CatalogSongsReader`),目录变了再读,读到之前按钮先不能点。
///
/// 以前每张卡片在 body 里同步读一遍:一屏八张专辑卡加几行艺人,目录的读连接被整库计算占着时主线程排在后面,
/// 等过看门狗的时限就被杀(PM-NTWKF2,80 万首的设备在曲库升级中)。
struct SearchResultSongsReader<Content: View>: View {
    let target: SearchResultActionTarget
    let resolved: [Song]? // crash-pattern: allow library-array-property songs of one search result the caller already read (bounded by its own read)
    @ViewBuilder let content: ([Song]) -> Content

    var body: some View {
        switch target {
        case .album(let id) where resolved == nil: CatalogSongsReader(group: .album(id), content: content)
        case .artist(let id) where resolved == nil: CatalogSongsReader(group: .artist(id), content: content)
        default: content(resolved ?? [])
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

extension SearchFolderSelection {
    struct Status: Equatable, Sendable {
        var canPlay = false
        var allLiked = false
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
