import Foundation
import PrimuseKit
import SwiftUI

extension View {
    /// 按冻结歌曲快照呈现相似歌曲，避免播放页自然切歌时种子与结果列表错位。
    @ViewBuilder
    func similarSongsPanel(
        item: Binding<Song?>,
        arrowEdge: Edge = .trailing
    ) -> some View {
        #if os(macOS)
        popover(item: item, arrowEdge: arrowEdge) { seed in
            MacSimilarSongsPopover(seed: seed) { item.wrappedValue = nil }
        }
        #else
        sheet(item: item) { seed in
            SimilarSongsSheet(seed: seed)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .playerPresentationColorScheme()
        }
        #endif
    }
}

struct SongRowOfflineFailureAccessibilityAction: ViewModifier {
    let isFailed: Bool
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isFailed {
            content.accessibilityAction(named: Text("offline_download_failed"), action)
        } else {
            content
        }
    }
}

/// List rows already carry catalog-materialized `Song` values; re-querying
/// `library.song(id:)` per row would register every row on
/// `visibleSongCollectionRevision` and hit SQLite on row-cache misses.
@MainActor
enum SongRowLatest {
    static func song(_ song: Song, library: MusicLibrary) -> Song {
        song
    }
}

/// Defers song row menu construction until the user opens a context menu or
/// trailing action menu, preventing per-row SQLite neighbor queries and
/// service subscriptions during scrolling.
struct SongRowDeferredMenuContent<Content: View>: View {
    private let build: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.build = content
    }

    var body: some View {
        build()
    }
}

/// 歌曲行的菜单内容从这一行拿的几样。
struct SongRowMenuKey: Equatable {
    let song: Song
    let entryPoint: SingleSongScrapeEntryPoint
    let detailsState: SongDetailsState
    let canDeleteSourceFile: Bool
    let isStandaloneMenu: Bool
    let selection: ObjectIdentifier?
    let removesFromPlaylist: Bool
    let movesToTop: Bool
    let unpins: Bool
    let catalogOnly: CatalogOnlySongRowPresentation?
}

extension SongRowView {
    func menuKey(_ entryPoint: SingleSongScrapeEntryPoint) -> SongRowMenuKey {
        SongRowMenuKey(
            song: song,
            entryPoint: entryPoint,
            detailsState: detailsState,
            canDeleteSourceFile: canDeleteSourceFile,
            isStandaloneMenu: actionsOnly,
            selection: selection.map { ObjectIdentifier($0) },
            removesFromPlaylist: onRemoveFromPlaylist != nil,
            movesToTop: onMoveToTop != nil,
            unpins: onUnpin != nil,
            catalogOnly: catalogOnlyPresentation
        )
    }
}

/// 歌曲行的长按菜单和尾部 ⋯ 菜单:点开时才建,这一行给的几样没变就不重建(见 `StableMenuContent`)。
///
/// 别的歌写回曲库、别处写一次设置,歌单页和这一行都可能重画,每次都带来一份新的闭包;不比一下,开着的菜单
/// 就跟着重建、滚回顶部。歌单页给的「移出歌单」「置顶」都按歌的 id 做,留着先前那份闭包也对;
/// 下载、多选这些菜单自己读的状态照常由里面观察。
struct SongRowStableMenuContent<Content: View>: View {
    private let key: () -> SongRowMenuKey
    private let content: () -> Content

    init(key: @autoclosure @escaping () -> SongRowMenuKey, @ViewBuilder content: @escaping () -> Content) {
        self.key = key
        self.content = content
    }

    var body: some View {
        StableMenuContent(key()) { _ in
            SongRowDeferredMenuContent(content: content)
        }
    }
}

/// 单曲菜单「编辑」里跟读标签、撤销刮削有关的几项。音乐源的计数、别的歌正在重读都会让这里重算,
/// 单独一个视图,显示的没变就不带着菜单重建;这一行换了资料,几项带着的歌也换成新的。
struct SongRowTagRecoveryItems: View {
    @Environment(MetadataBackfillService.self) private var backfill
    let song: Song
    let offersSourceCheck: Bool
    let onUndoScrape: () -> Void
    let onReread: () -> Void
    let onRestore: () -> Void
    let onCheckSource: () -> Void

    private struct Shown: Equatable {
        let song: Song
        let canUndoScrape: Bool
        let canReread: Bool
        let isReading: Bool
        let canRestore: Bool
        let canCheckSource: Bool
    }

    private var shown: Shown {
        Shown(
            song: song,
            canUndoScrape: ScrapeUndoStore.shared.records[song.id] != nil,
            canReread: backfill.canRereadTags(for: song),
            isReading: backfill.isRereadingTags(songID: song.id),
            // 手动编辑或刮削改过的歌才有可恢复的东西。
            canRestore: song.userMetadataEditedAt != nil,
            canCheckSource: offersSourceCheck
        )
    }

    var body: some View {
        StableMenuContent(shown) { shown in
            if shown.canUndoScrape {
                Button(action: onUndoScrape) {
                    Label(String(localized: "scrape_undo"), systemImage: "arrow.uturn.backward.circle")
                }
            }

            if shown.canReread {
                Button(action: onReread) {
                    Label(
                        String(localized: shown.isReading ? "reread_song_tags_in_progress" : "reread_song_tags"),
                        systemImage: "arrow.clockwise"
                    )
                }
                .disabled(shown.isReading)
            }

            if shown.canRestore {
                Button(action: onRestore) {
                    Label(String(localized: "restore_file_tags"), systemImage: "arrow.uturn.backward")
                }
                .disabled(shown.isReading)
            }

            if shown.canCheckSource {
                Button(action: onCheckSource) {
                    Label(String(localized: "song_details_check_source"), systemImage: "network")
                }
            }
        }
    }
}

extension EnvironmentValues {
    /// 这几行就在那张专辑的页面里,菜单不再给「前往专辑」。
    @Entry var songMenuHidesAlbumLink = false
}

/// 单曲菜单里的「前往专辑」(#737)。没写专辑的歌、有声书,和专辑页自己的曲目不给这一项。
/// 给不给只看这首歌自己的信息:打开菜单时不在主线程上查曲库,别的歌写回曲库也不带着开着的菜单重建。点下去才去找那张专辑。
struct SongRowAlbumMenuItem: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.songMenuHidesAlbumLink) private var isHidden
    #if os(iOS)
    @Environment(\.openLibraryDestination) private var openLibraryDestination
    #endif
    let song: Song

    private var isOffered: Bool {
        #if os(iOS)
        guard openLibraryDestination != nil else { return false }
        #endif
        guard !isHidden, !library.nonMusicSongIDs.contains(song.id) else { return false }
        return song.albumID != nil || song.albumTitle?.isEmpty == false
    }

    var body: some View {
        StableMenuContent(isOffered) { isOffered in
            if isOffered {
                Button { Task { await open() } } label: {
                    Label(String(localized: "go_to_album"), systemImage: "square.stack")
                }
            }
        }
    }

    private func open() async {
        let album = await library.linkedMetadataEntitiesWhenAvailable(for: song)?.album
            ?? CatalogAlbumNavigation.fallbackCatalogAlbum(for: song, in: library)
        #if os(iOS)
        // 专辑刚被改名、合并而找不到时,至少带到资料库里的这首歌。
        openLibraryDestination?(album.map { .album($0) } ?? .song(song.id))
        #elseif os(macOS)
        guard let album else { return }
        NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
        #endif
    }
}

/// 单曲菜单里的「喜欢 / 不喜欢」(#193),歌曲菜单与 Mac 右键菜单共用。两者互斥,点了一个
/// 就撤掉另一个。单独成一个视图:喜欢状态只在这里读,别处喜欢一首歌时只重算这两项,
/// 不让整张列表的每一行都跟着重建 (#156)。任何一张歌单换了成员(扫描后跟服务器同步、iCloud 送来)这里也重算,
/// 这两项没变,开着的菜单不跟着重建。
struct SongFeedbackMenuButtons: View {
    @Environment(MusicLibrary.self) private var library
    let songID: String

    private struct Shown: Equatable {
        let songID: String
        let isLiked: Bool
        /// 有声书的章节、环境音本来就不会被随机或推荐挑中,「不喜欢」对它们没有意义,不给这一项时为 nil。
        let isDisliked: Bool?
    }

    private var shown: Shown {
        Shown(
            songID: songID,
            isLiked: library.isLiked(songID: songID),
            isDisliked: library.nonMusicSongIDs.contains(songID) ? nil : library.isDisliked(songID: songID)
        )
    }

    var body: some View {
        StableMenuContent(shown) { shown in
            Button {
                PMHaptics.likeToggled(isLiked: !shown.isLiked)
                library.toggleLiked(songID: shown.songID)
            } label: {
                if shown.isLiked {
                    Label(String(localized: "a11y_unlike"), systemImage: LikeSymbolStyle.current.filled)
                        .labelStyle(.titleAndIcon)
                } else {
                    Label(String(localized: "a11y_like"), systemImage: LikeSymbolStyle.current.outline)
                        .labelStyle(.titleAndIcon)
                }
            }
            if let isDisliked = shown.isDisliked {
                Button {
                    library.toggleDisliked(songID: shown.songID)
                } label: {
                    if isDisliked {
                        Label(String(localized: "song_undislike"), systemImage: "hand.thumbsdown.fill")
                            .labelStyle(.titleAndIcon)
                    } else {
                        Label(String(localized: "song_dislike"), systemImage: "hand.thumbsdown")
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
        }
    }
}

/// 单曲菜单里的「随机时连播」(#335):这首和专辑里相邻的上一首 / 下一首,随机播放时连着放。
/// 单独成一个视图,理由同 `SongFeedbackMenuButtons`。没有专辑曲序可依的歌(散曲、有声内容)不出现。
struct SongShuffleLinkMenu: View {
    @Environment(MusicLibrary.self) private var library
    let songID: String

    private struct Shown: Equatable {
        let songID: String
        let state: ShuffleLinkMenuState?
    }

    var body: some View {
        StableMenuContent(Shown(songID: songID, state: ShuffleLinkMenuState(songID: songID, library: library))) { shown in
            if let state = shown.state {
                ShuffleLinkMenu(state: state) { direction, isLinked in
                    library.setShuffleLinked(songID: shown.songID, direction: direction, isLinked: isLinked)
                }
            }
        }
    }
}
