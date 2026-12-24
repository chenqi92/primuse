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

    /// 主舞台和「歌单续播」可以挑的歌单：记着进度、还在的那几张。
    var stageCandidates: [TVPlaylist] { [liked] + ratings + mine + smart }

    private static func empty(id: String, name: String, kind: TVPlaylistKind) -> TVPlaylist {
        TVPlaylist(id: id, name: name, kind: kind, count: 0, artworkSignature: id, artworkCandidates: [])
    }
}

/// One request to enter the page from the tab bar. It stays pending until the stage exists, and lapses as soon as the
/// user picks a place themselves. The Down press that enters the page also moves focus naturally (onto a shelf while
/// the stage is still empty); that first landing is part of entering, any later move inside the page is a choice. So is
/// every move away from the target once focus has been there, even back to the first landing.
struct TVPlaylistsEntryRequest: Equatable {
    private(set) var request = 0
    /// Where entering has brought focus so far: the natural landing, then the target.
    private var landing: String?
    private var isSettled = false

    var isPending: Bool { request > 0 && !isSettled }

    /// `focused` is where focus already is in the page: the natural move can arrive before the request does.
    mutating func begin(_ request: Int, focused: String?) {
        guard request != self.request else { return }
        self.request = request
        landing = focused
        isSettled = false
    }

    mutating func focusMoved(to id: String?, target: String?) {
        guard isPending, let id else { return }
        if landing == nil || id == target {
            landing = id
        } else if id != landing {
            isSettled = true
        }
    }

    mutating func settle() { isSettled = true }
}

/// Carries out `TVPlaylistsEntryRequest`. A separate modifier, so that following focus does not re-evaluate the page.
struct TVPlaylistsEntryFocus: ViewModifier {
    /// 0: nothing requested, or the request was withdrawn (focus went back to the tab bar, another tab was shown).
    let request: Int
    /// The stage button to focus; nil while the stage is still being prepared.
    let target: String?
    /// A cover opened from this page is showing: whatever opened it is where focus belongs afterwards.
    let isCovered: Bool
    let focus: FocusState<String?>.Binding
    @State private var entry = TVPlaylistsEntryRequest()

    private struct Key: Equatable {
        let request: Int
        let target: String?
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: focus.wrappedValue) { _, id in entry.focusMoved(to: id, target: target) }
            .onChange(of: isCovered) { _, covered in
                if covered { entry.settle() }
            }
            .task(id: Key(request: request, target: target)) {
                entry.begin(request, focused: focus.wrappedValue)
                guard entry.isPending, let target else { return }
                await Task.yield()
                // Focus set before a newly inserted button is laid out is dropped: set it again until it sticks.
                for _ in 0..<8 {
                    guard !Task.isCancelled else { return }
                    // `onChange` may not have reported the latest move yet: do not overwrite it.
                    entry.focusMoved(to: focus.wrappedValue, target: target)
                    guard entry.isPending else { return }
                    focus.wrappedValue = target
                    do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
                    if focus.wrappedValue == target { break }
                }
                entry.settle()
            }
    }
}

/// 一级页「歌单」。顶上是全出血主舞台：最近能接着听的那张歌单（没有就是「我喜欢」），
/// 它各张专辑的封面斜着铺成一面墙，背景钉在屏幕上、往下滚时压暗（同首页新风格）。下面依次是
/// 「歌单续播」（带进度）、「个性私藏」、并排的「超赞歌单」和「星级精选」、「智能歌单」。
/// 后面几排的卡片画成封套、碟片还是拼贴，由「个性私藏」右边的「卡片样式」选。
struct TVPlaylistsView: View {
    @Environment(TVStore.self) private var store
    var focusRequest = 0
    var openPlayer: () -> Void = {}
    var onModalPresentationChanged: (Bool) -> Void = { _ in }
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ratingsEnabled = false
    @AppStorage(PlaylistListOrder.storageKey) private var order = PlaylistListOrder.custom.rawValue
    @AppStorage(TVPlaylistCardStyle.storageKey) private var cardStyle = TVPlaylistCardStyle.default.rawValue
    @State private var selected: TVPlaylist?
    @State private var showsAll = false
    @State private var showsCreate = false
    @State private var feature: TVPlaylistFeature?
    @FocusState private var focusedID: String?
    @State private var returnID: String?
    /// A cover presented by one of the cards (details, rename, description).
    @State private var cardShowsCover = false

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
        let metrics = TVPlaylistCardMetrics(shelf: .resolved(cardStyle))
        ZStack {
            TVColor.bg.ignoresSafeArea()
            GeometryReader { geo in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        Group {
                            if let feature {
                                TVPlaylistsStage(feature: feature, room: TVHomeStageRoom(geo), focus: $focusedID,
                                                 openPlayer: openPlayer, open: { open($0, from: TVPlaylistsStage.FocusID.open) })
                            } else {
                                Color.clear.frame(height: TVPlaylistsStage.height)
                            }
                        }
                        .modifier(TVHomeStageTopTracking(tab: .playlists))

                        // 纵向最多四排。先确定各排高度，避免首次下移焦点时滚动偏移被重新估算，按钮落到顶栏后面。
                        VStack(alignment: .leading, spacing: 40) {
                            if let progress = feature?.inProgress, !progress.isEmpty {
                                inProgressRow(progress)
                            }
                            mineShelf(index.mine, metrics: metrics)
                            collectionsShelf(index, metrics: metrics)
                            if !index.smart.isEmpty {
                                TVPlaylistShelf(title: String(localized: "smart_playlists_section"),
                                                count: index.smart.count, metrics: metrics) {
                                    ForEach(index.smart) { card($0, metrics: metrics) }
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
            let next = await store.playlistFeature(candidates: index.stageCandidates, liked: index.liked)
            guard !Task.isCancelled else { return }
            if next != feature { feature = next }
        }
        .modifier(TVPlaylistsEntryFocus(
            request: focusRequest, target: feature?.entryFocusID,
            isCovered: selected != nil || showsAll || showsCreate || cardShowsCover, focus: $focusedID
        ))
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

    // MARK: - 歌单续播

    private func inProgressRow(_ items: [TVPlaylistProgress]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("playlist_page_in_progress").tvFont(.sectionTitle)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 28) {
                    ForEach(items) { item in
                        let focusID = "playlists.progress.\(item.playlist.id)"
                        TVPlaylistProgressCard(item: item, focus: $focusedID, focusID: focusID) {
                            open(item.playlist, from: focusID)
                        }
                    }
                }
                .padding(.vertical, 26)
                .padding(.horizontal, 20)
            }
            .scrollClipDisabled()
            .padding(.horizontal, -20)
            .focusSection()
        }
    }

    // MARK: - 几排卡片

    private func mineShelf(_ mine: [TVPlaylist], metrics: TVPlaylistCardMetrics) -> some View {
        TVPlaylistShelf(title: PMString("ext.tv.playlists.collection"), count: mine.count, metrics: metrics) {
            if mine.isEmpty {
                TVPlaylistDashedCard(title: String(localized: "new_playlist"), systemImage: "plus",
                                     caption: String(localized: "no_playlists"), metrics: metrics) { showsCreate = true }
                    .focused($focusedID, equals: "playlists.mine.createCard")
                    .accessibilityIdentifier("tv.playlists.createCard")
            } else {
                ForEach(mine) { card($0, metrics: metrics) }
            }
        } actions: {
            TVPlaylistCardStyleMenu(look: .pill, focusBinding: $focusedID, focusID: "playlists.mine.style")
            TVPillButton(title: String(localized: "new_playlist"), systemImage: "plus",
                         focusBinding: $focusedID, focusID: "playlists.mine.create") { showsCreate = true }
                .accessibilityIdentifier("tv.playlists.create")
            TVPillButton(title: String(localized: "see_all"), systemImage: "square.grid.2x2",
                         focusBinding: $focusedID, focusID: "playlists.mine.all") { showsAll = true }
                .accessibilityIdentifier("tv.playlists.all")
        }
    }

    /// 「超赞歌单」（「我喜欢」那一张）和「星级精选」（三档星级，星级没打开时是打开它的开关）并排成一行，
    /// 不让哪一排只孤零零地摆着一张。
    private func collectionsShelf(_ index: TVPlaylistIndex, metrics: TVPlaylistCardMetrics) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: metrics.shelfSpacing + 32) {
                TVPlaylistShelfGroup(title: String(localized: "playlist_page_liked_section"), metrics: metrics) {
                    card(index.liked, metrics: metrics)
                        .accessibilityIdentifier("tv.playlists.index.\(index.liked.id)")
                }
                TVPlaylistShelfGroup(title: PMString("ext.tv.playlists.rated"), metrics: metrics) {
                    if ratingsEnabled {
                        ForEach(index.ratings) { rating in
                            card(rating, metrics: metrics).accessibilityIdentifier("tv.playlists.index.\(rating.id)")
                        }
                    } else {
                        // 「星级精选」已经写在上面了，这里写按下去会怎样。
                        TVPlaylistDashedCard(title: String(localized: "library_review_feature_title"), systemImage: "star",
                                             caption: String(localized: "enable"), metrics: metrics) { ratingsEnabled = true }
                            .focused($focusedID, equals: "playlists.ratings.enable")
                    }
                }
            }
            .padding(.horizontal, 20)
        }
        .scrollClipDisabled()
        .padding(.horizontal, -20)
        .focusSection()
    }

    private func card(_ playlist: TVPlaylist, metrics: TVPlaylistCardMetrics) -> some View {
        TVPlaylistCard(playlist: playlist, metrics: metrics, action: openPlayer,
                       onModalPresentationChanged: { active in
                           cardShowsCover = active
                           onModalPresentationChanged(active)
                       })
            .focused($focusedID, equals: "playlists.card.\(playlist.id)")
    }
}

enum TVPlaylistShelfRoom {
    /// 一排卡片上下各留多少：焦点放大、描边和影子伸得出去。
    static let vertical: CGFloat = 30
    static let belowTitle: CGFloat = 4
}

/// 一排横向滚动的歌单卡片：标题、个数，右边可以放几颗按钮（往上按就到）。
struct TVPlaylistShelf<Cards: View, Actions: View>: View {
    let title: String
    let count: Int
    let metrics: TVPlaylistCardMetrics
    @ViewBuilder var cards: () -> Cards
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: TVPlaylistShelfRoom.belowTitle) {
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
                LazyHStack(alignment: .top, spacing: metrics.shelfSpacing) { cards() }
                    // 高度直接给定，不等懒加载的第一张卡片量出来。
                    .frame(height: metrics.height, alignment: .top)
                    .padding(.vertical, TVPlaylistShelfRoom.vertical)
                    .padding(.horizontal, 20)
            }
            .scrollClipDisabled()
            .padding(.horizontal, -20)
            .focusSection()
        }
    }
}

/// 并排的一组：标题和下面几张卡片。上下留的地方和单独一排时一样。
struct TVPlaylistShelfGroup<Cards: View>: View {
    let title: String
    let metrics: TVPlaylistCardMetrics
    @ViewBuilder var cards: () -> Cards

    var body: some View {
        VStack(alignment: .leading, spacing: TVPlaylistShelfRoom.belowTitle) {
            Text(verbatim: title).tvFont(.sectionTitle).lineLimit(1)
            HStack(alignment: .top, spacing: metrics.shelfSpacing) { cards() }
                .frame(height: metrics.height, alignment: .top)
                .padding(.vertical, TVPlaylistShelfRoom.vertical)
        }
    }
}

/// 「歌单续播」里的一张：小拼贴、名字、听到第几首、一道进度条。按下打开歌单（那边问继续还是从头）。
struct TVPlaylistProgressCard: View {
    let item: TVPlaylistProgress
    let focus: FocusState<String?>.Binding
    let focusID: String
    let action: () -> Void

    var body: some View {
        let fraction = item.total > 0 ? CGFloat(item.index + 1) / CGFloat(item.total) : 0
        TVFocusButton(radius: 20, scale: 1.04, lift: 6, action: action, focusBinding: focus, focusID: focusID) { focused in
            HStack(spacing: 20) {
                TVPlaylistMosaic(playlist: item.playlist, side: 104)
                    .frame(width: 104, height: 104)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.playlist.name)
                        .tvFont(size: 26, weight: .heavy, design: .serif, relativeTo: .headline)
                        .lineLimit(1)
                    Text(verbatim: String(format: String(localized: "playlist_page_progress_format"),
                                          item.index + 1, item.total))
                        .tvFont(.caption)
                        .monospacedDigit()
                        .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                    Capsule()
                        .fill(TVColor.surfaceStrong)
                        .frame(height: 6)
                        .overlay(alignment: .leading) {
                            Capsule().fill(TVColor.text.opacity(0.8)).frame(width: 200 * fraction)
                        }
                        .frame(width: 200)
                        .padding(.top, 4)
                }
                .frame(width: 220, alignment: .leading)
            }
            .padding(14)
            .padding(.trailing, 10)
            .background(focused ? TVColor.surfaceStrong : TVColor.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: item.playlist.name))
        .accessibilityValue(Text(verbatim: String(format: String(localized: "playlist_page_progress_format"),
                                                  item.index + 1, item.total)))
        .accessibilityAddTraits(.isButton)
    }
}
#endif
