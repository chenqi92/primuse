#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 歌单页要摆的几组：「我喜欢」、三档星级、自己的歌单（按歌单页选的排序）、智能歌单。「不喜欢的歌」只在「查看全部」里。
@MainActor
struct TVPlaylistIndex {
    let liked: TVPlaylist
    let ratings: [TVPlaylist]
    let mine: [TVPlaylist]
    let smart: [TVPlaylist]

    init(ordered: [TVPlaylist], rated: [TVPlaylist], ratingsEnabled: Bool) {
        liked = ordered.first { $0.kind == .liked } ?? Self.empty(
            id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"), kind: .liked
        )
        ratings = ratingsEnabled ? TVStore.ratingPlaylistRatings.map { value in
            let id = "rating:\(value)"
            if let existing = rated.first(where: { $0.id == id }) { return existing }
            let format = value == 5 ? String(localized: "library_review_star_format")
                : String(localized: "library_review_star_at_least_format")
            return Self.empty(id: id, name: String(format: format, value), kind: .rated)
        } : []
        mine = ordered.filter { $0.kind == .normal }
        smart = ordered.filter { $0.kind == .smart }
    }

    /// 主舞台可以挑的歌单：记着进度、还在的那几张。
    var stageCandidates: [TVPlaylist] { [liked] + ratings + mine + smart }

    private static func empty(id: String, name: String, kind: TVPlaylistKind) -> TVPlaylist {
        TVPlaylist(id: id, name: name, kind: kind, count: 0, artworkSignature: id, artworkCandidates: [])
    }
}

/// 一级页「歌单」：和首页新风格同一套版式。顶上是全出血主舞台（最近能接着听的歌单，没有就是「我喜欢」），
/// 下面一排「我喜欢」和星级的取色方块，再往下是自己的歌单和智能歌单两排封面。主舞台的背景铺到顶栏底下、钉在屏幕上，
/// 往下滚时压暗（同首页，见 `TVStageBackdrop`）。
struct TVPlaylistsView: View {
    @Environment(TVStore.self) private var store
    var focusRequest = 0
    var openPlayer: () -> Void = {}
    var onModalPresentationChanged: (Bool) -> Void = { _ in }
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ratingsEnabled = false
    @AppStorage(PlaylistListOrder.storageKey) private var order = PlaylistListOrder.custom.rawValue
    @State private var selected: TVPlaylist?
    @State private var showsAll = false
    @State private var showsCreate = false
    @State private var feature: TVPlaylistFeature?
    @FocusState private var focusedID: String?
    @State private var returnID: String?
    @State private var appliedFocusRequest = 0

    private struct FeatureKey: Equatable {
        let ledger: UInt
        let content: Int
        let current: String?
        let ratings: Bool
        let order: String
    }

    var body: some View {
        let index = TVPlaylistIndex(
            ordered: store.playlists(ordered: .resolved(order)),
            rated: ratingsEnabled ? store.ratingPlaylists : [],
            ratingsEnabled: ratingsEnabled
        )
        let featureKey = FeatureKey(
            ledger: PlaylistResumeLedger.shared.revision, content: store.libraryContentRevision,
            current: store.hasNowPlaying ? store.nowPlaying.songID : nil, ratings: ratingsEnabled, order: order
        )
        ZStack {
            TVColor.bg.ignoresSafeArea()
            GeometryReader { geo in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        Group {
                            if let feature {
                                TVPlaylistsStage(feature: feature, room: TVHomeStageRoom(geo), focus: $focusedID,
                                                 openPlayer: openPlayer, open: { open($0, from: TVPlaylistsStage.FocusID.open) })
                            } else {
                                Color.clear.frame(height: TVPlaylistsStage.height)
                            }
                        }
                        .modifier(TVHomeStageTopTracking(tab: .playlists))

                        LazyVStack(alignment: .leading, spacing: 44) {
                            collectionTiles(index)
                            mineShelf(index.mine)
                            if !index.smart.isEmpty {
                                TVPlaylistShelf(title: String(localized: "smart_playlists_section"), count: index.smart.count) {
                                    ForEach(index.smart) { card($0) }
                                } actions: {
                                    EmptyView()
                                }
                            }
                        }
                        .padding(.horizontal, TVSpace.pageH)
                    }
                    .padding(.bottom, TVSpace.pageBottom)
                    .foregroundStyle(TVColor.text)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .scrollClipDisabled()
                .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
                .overlay(alignment: .top) { TVHomeTopScrim(safeAreaTop: geo.safeAreaInsets.top, tab: .playlists) }
            }
        }
        .task(id: featureKey) {
            feature = store.playlistFeature(candidates: index.stageCandidates, liked: index.liked)
        }
        .task(id: focusRequest) {
            guard focusRequest > 0, appliedFocusRequest != focusRequest else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            appliedFocusRequest = focusRequest
            focusedID = TVPlaylistsStage.FocusID.primary
        }
        .tvFullScreenCover(item: $selected, onDismiss: { focusedID = returnID }) { playlist in
            TVPlaylistDetailView(playlist: playlist, openPlayer: openPlayer)
        }
        .tvFullScreenCover(isPresented: $showsAll) {
            TVPrivatePlaylistsView(openPlayer: openPlayer)
        }
        .tvFullScreenCover(isPresented: $showsCreate) { TVPlaylistNameView(mode: .create) }
        .onChange(of: selected != nil || showsAll || showsCreate) { _, active in
            onModalPresentationChanged(active)
        }
        .onDisappear {
            if selected != nil || showsAll || showsCreate { onModalPresentationChanged(false) }
        }
    }

    private func open(_ playlist: TVPlaylist, from focusID: String) {
        returnID = focusID
        selected = playlist
    }

    // MARK: - 「我喜欢」与星级

    /// 主舞台下面紧挨着的一排取色方块。星级没打开时最后一块是打开它的开关。
    private func collectionTiles(_ index: TVPlaylistIndex) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 28) {
                collectionTile(index.liked)
                if ratingsEnabled {
                    ForEach(index.ratings) { collectionTile($0) }
                } else {
                    TVPlaylistCollectionTile(
                        title: String(localized: "library_review_feature_title"),
                        subtitle: PMString("ext.tv.playlists.rated"),
                        symbol: "star", tint: TVColor.surfaceStrong, tint2: TVColor.surface, dashed: true,
                        focus: $focusedID, focusID: "playlists.ratings.enable"
                    ) { ratingsEnabled = true }
                }
            }
            .padding(.vertical, 26)
            .padding(.horizontal, 20)
        }
        .scrollClipDisabled()
        .padding(.horizontal, -20)
        .focusSection()
    }

    private func collectionTile(_ playlist: TVPlaylist) -> some View {
        let (tint, tint2) = store.playlistTints(playlist)
        return TVPlaylistCollectionTile(
            title: playlist.name, subtitle: PMString("ext.tv.songsCount", playlist.count),
            symbol: playlist.stageEyebrow.symbol, tint: tint, tint2: tint2,
            focus: $focusedID, focusID: "playlists.tile.\(playlist.id)"
        ) { open(playlist, from: "playlists.tile.\(playlist.id)") }
        .accessibilityIdentifier("tv.playlists.index.\(playlist.id)")
    }

    // MARK: - 自己的歌单

    private func mineShelf(_ mine: [TVPlaylist]) -> some View {
        TVPlaylistShelf(title: PMString("ext.tv.playlists.collection"), count: mine.count) {
            if mine.isEmpty {
                TVPlaylistCreateCard(width: TVPlaylistShelfMetrics.cardWidth) { showsCreate = true }
            } else {
                ForEach(mine) { card($0) }
            }
        } actions: {
            TVPillButton(title: String(localized: "new_playlist"), systemImage: "plus") { showsCreate = true }
                .accessibilityIdentifier("tv.playlists.create")
            TVPillButton(title: String(localized: "see_all"), systemImage: "square.grid.2x2") { showsAll = true }
                .accessibilityIdentifier("tv.playlists.all")
        }
    }

    private func card(_ playlist: TVPlaylist) -> some View {
        TVPlaylistCard(playlist: playlist, width: TVPlaylistShelfMetrics.cardWidth, aspect: 1, action: openPlayer,
                       onModalPresentationChanged: onModalPresentationChanged)
    }
}

enum TVPlaylistShelfMetrics {
    /// 一排里一张封面的宽度（方形）：1920 宽的屏上一屏露出五张多一点，看得出还能往右翻。
    static let cardWidth: CGFloat = 280
}

/// 一排横向滚动的歌单封面：标题、个数，右边可以放几颗按钮（往上按就到）。
struct TVPlaylistShelf<Cards: View, Actions: View>: View {
    let title: String
    let count: Int
    @ViewBuilder var cards: () -> Cards
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 16) {
                Text(verbatim: title).tvFont(.sectionTitle)
                if count > 0 {
                    Text(verbatim: TVFmt.count(count))
                        .tvFont(.caption, weight: .semibold).monospacedDigit()
                        .foregroundStyle(TVColor.textFaint)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(TVColor.surface, in: Capsule())
                }
                Spacer(minLength: 16)
                actions()
            }
            .focusSection()
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 36) { cards() }
                    .padding(.vertical, 30)
                    .padding(.horizontal, 20)
            }
            .scrollClipDisabled()
            .padding(.horizontal, -20)
            .focusSection()
        }
    }
}

/// 「我喜欢」和星级那一排的方块：取色渐变、角上一个放大的淡字形、名字和首数。
struct TVPlaylistCollectionTile: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let tint2: Color
    var dashed = false
    let focus: FocusState<String?>.Binding
    let focusID: String
    let action: () -> Void

    var body: some View {
        TVFocusButton(radius: 26, scale: 1.05, lift: 8, action: action, focusBinding: focus, focusID: focusID) { focused in
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [tint, tint2], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [.white.opacity(focused ? 0.26 : 0.16), .clear],
                               center: .init(x: 0.18, y: 0.1), startRadius: 4, endRadius: 300)
                Image(systemName: symbol)
                    .font(.system(size: 150, weight: .semibold))
                    .foregroundStyle(.white.opacity(dashed ? 0.10 : 0.16))
                    .rotationEffect(.degrees(-12))
                    .offset(x: 250, y: -54)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 30, weight: .semibold))
                        .padding(.bottom, 8)
                        .accessibilityHidden(true)
                    Text(verbatim: title).tvFont(.cardTitle, weight: .bold).lineLimit(1).minimumScaleFactor(0.8)
                    Text(verbatim: subtitle).tvFont(.caption).monospacedDigit().opacity(0.82).lineLimit(1)
                }
                .foregroundStyle(dashed ? TVColor.text : .white)
                .padding(26)
            }
            .frame(width: 380, height: 210)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay {
                if dashed {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(TVColor.textFaint.opacity(0.5), style: StrokeStyle(lineWidth: 2, dash: [8, 7]))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: subtitle))
        .accessibilityAddTraits(.isButton)
    }
}

/// 一张歌单都还没有时，「我的私藏」那一排放一张虚线的「新建歌单」。
struct TVPlaylistCreateCard: View {
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: action) {
                ZStack {
                    TVColor.surface
                    VStack(spacing: 14) {
                        Image(systemName: "plus").font(.system(size: 56, weight: .medium))
                        Text("new_playlist").tvFont(.cardTitle)
                    }
                    .foregroundStyle(TVColor.textMuted)
                }
                .frame(width: width, height: width)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(TVColor.textFaint.opacity(0.45), style: StrokeStyle(lineWidth: 2, dash: [8, 7]))
                }
            }
            .buttonStyle(.card)
            .accessibilityIdentifier("tv.playlists.createCard")
            Text("no_playlists").tvFont(.caption).foregroundStyle(TVColor.textFaint)
        }
        .frame(width: width, alignment: .leading)
    }
}
#endif
