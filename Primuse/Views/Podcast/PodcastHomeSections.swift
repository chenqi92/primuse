import PrimuseKit
import SwiftUI

/// 首页等处推进播客页面用的值。挂了 `podcastRouteDestinations()` 的导航栈都认。
enum PodcastRoute: Hashable {
    case show(String)
    case episode(String)
    /// 资料库里的节目(自己的文件、Audiobookshelf 这类媒体服务的播客库)。
    case libraryShow(String)
}

extension View {
    func podcastRouteDestinations() -> some View {
        navigationDestination(for: PodcastRoute.self) { route in
            switch route {
            case .show(let id):
                PodcastShowDetailView(source: .show(id))
            case .episode(let id):
                PodcastEpisodeDetailView(episodeID: id)
            case .libraryShow(let id):
                SpokenWordBookDetailView(bookID: id, collection: .localPodcasts).podcastPushedPageChrome()
            }
        }
    }
}

/// 首页播客那一块此刻要画的东西:订阅里最近的单集和资料库里的节目按日期并成一排。
/// 手机、iPad 与 Mac 的默认首页共用。
struct HomePodcastShelf {
    enum Card: Identifiable {
        case episode(PodcastEpisode, continuing: [PodcastEpisode])
        case libraryShow(HomeLibraryPodcastShow)

        var id: String {
            switch self {
            case .episode(let episode, _): "episode:" + episode.id
            case .libraryShow(let show): "library:" + show.id
            }
        }
    }

    let content: HomePodcastShelfPolicy.Content
    let cards: [Card]

    /// - Parameters:
    ///   - latest: 订阅里最近的单集,从新到旧;点一集接着放它后面的。
    ///   - libraryShows: 资料库里的节目,按最新一集从新到旧;还没读到时是 nil。
    init(
        latest: [PodcastEpisode], subscriptionsLoaded: Bool, hasSubscriptions: Bool,
        libraryShows: [HomeLibraryPodcastShow]?, limit: Int
    ) {
        let shows = libraryShows ?? []
        content = HomePodcastShelfPolicy.content(
            subscriptionsLoaded: subscriptionsLoaded, hasSubscriptions: hasSubscriptions,
            episodeCount: latest.count, libraryShowCount: libraryShows?.count
        )
        cards = HomePodcastShelfPolicy.merged(
            subscribedDates: latest.map(\.publishedAt), libraryDates: shows.map(\.newestDate), limit: max(limit, 1)
        ).map { slot -> Card in
            switch slot {
            case .subscribed(let index): return .episode(latest[index], continuing: Array(latest.dropFirst(index + 1)))
            case .library(let index): return .libraryShow(shows[index])
            }
        }
    }

    @MainActor
    init(limit: Int, library: MusicLibrary, store: PodcastStore = .shared) {
        self.init(
            latest: store.latestEpisodes(limit: max(limit, 1)), subscriptionsLoaded: store.isLoaded,
            hasSubscriptions: !store.shows.isEmpty,
            libraryShows: HomeLibraryPodcastShows.shared(for: library).shows, limit: limit
        )
    }
}

/// 不占面积的一片,垫在首页播客那一块后面:读订阅,曲库变了就请模型重读资料库节目。
/// 单独成一个视图,入库时跟着目录修订号重算的只有它,不是整排卡片。
struct HomePodcastShelfFollower: View {
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        Color.clear.task(id: LibraryHubPodcastPreview.Key(library)) {
            PodcastStore.shared.loadIfNeeded()
            HomeLibraryPodcastShows.shared(for: library).follow()
        }
    }
}

/// 首页「播客」:订阅里最近出的、还没听完的单集,和资料库里的节目(各显示最新的一集),横排卡片。
/// 一档都没订、资料库里也没有节目时是一张邀请卡,点了进播客页去发现。
struct HomePodcastsSection: View {
    var limit = 10
    var openSpace: (ListeningSpace) -> Void

    @Environment(MusicLibrary.self) private var library

    var body: some View {
        let shelf = HomePodcastShelf(limit: limit, library: library)
        VStack(alignment: .leading, spacing: 10) {
            if shelf.content == .invitation {
                PodcastInviteCard { openSpace(.podcast) }
                    .padding(.horizontal, 16)
            } else {
                HomeSpaceSectionHeader(
                    titleKey: "home_section_podcasts",
                    actionKey: "home_podcasts_open_all",
                    action: { openSpace(.podcast) }
                )
                if shelf.cards.isEmpty {
                    Text(shelf.content == .caughtUp ? "podcast_all_caught_up" : "podcast_refreshing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 12) {
                            ForEach(shelf.cards) { card in
                                switch card {
                                case .episode(let episode, let continuing):
                                    HomePodcastEpisodeCard(
                                        episode: episode,
                                        show: PodcastStore.shared.show(id: episode.showID),
                                        continuing: continuing
                                    )
                                case .libraryShow(let show):
                                    HomeLibraryPodcastShowCard(show: show)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .pmStopsAtVerticalBar()
                }
            }
        }
        .background { HomePodcastShelfFollower() }
    }
}

/// 首页上的一集:封面角上一个播放键,点卡片进单集页。
/// 封面和上下几排的专辑、书一样大(`HomeCoverCardMetrics`)。
struct HomePodcastEpisodeCard: View {
    let episode: PodcastEpisode
    let show: PodcastShow?
    var continuing: [PodcastEpisode] = []

    @Environment(\.homeCoverCardWidth) private var width

    /// 播放键跟着封面缩放,手机横屏的小卡上也不小于 30。
    private var playButtonSize: CGFloat {
        min(36, max(30, (width * 0.23).rounded()))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // 封面和文字各是一个链接,播放键压在封面角上、不在链接里,点它只播不跳页。
            NavigationLink(value: PodcastRoute.episode(episode.id)) {
                PodcastArtwork(episode: episode, show: show, size: width, cornerRadius: HomeCoverCardMetrics.cornerRadius)
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottomTrailing) {
                PodcastPlayButton(episode: episode, continuing: continuing, size: playButtonSize,
                                  keyTint: SpokenWordProgressPlayGlyph.overArtworkTint)
                    .overArtworkKeyBackground()
                    .padding(8)
            }
            NavigationLink(value: PodcastRoute.episode(episode.id)) {
                HomePodcastCardCaption(showTitle: show?.title, title: episode.title, meta: meta)
                    .frame(width: width, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: width, alignment: .leading)
        .podcastEpisodeContextMenu(episode, continuing: continuing)
    }

    private var meta: String? {
        HomePodcastCardCaption.meta(date: episode.publishedAt, duration: episode.duration)
    }
}

/// 首页播客卡片封面下面的三行:节目名、单集标题、日期与时长。
struct HomePodcastCardCaption: View {
    let showTitle: String?
    let title: String
    let meta: String?

    static func meta(date: Date?, duration: TimeInterval?) -> String? {
        let parts = [PodcastFormat.date(date), PodcastFormat.duration(duration)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let showTitle {
                Text(showTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ListeningSpace.podcast.tint)
                    .lineLimit(1)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let meta {
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// 首页上的一档资料库节目:最新那一集的封面、标题与日期,点了进这档节目的页面,各集在里面。
struct HomeLibraryPodcastShowCard: View {
    let show: HomeLibraryPodcastShow

    @Environment(\.homeCoverCardWidth) private var width

    var body: some View {
        let episode = show.newestEpisode
        NavigationLink(value: PodcastRoute.libraryShow(show.id)) {
            VStack(alignment: .leading, spacing: 5) {
                HomeLibraryPodcastArtwork(episode: episode, size: width, cornerRadius: HomeCoverCardMetrics.cornerRadius)
                HomePodcastCardCaption(
                    showTitle: show.title, title: episode.title,
                    meta: HomePodcastCardCaption.meta(date: show.newestDate, duration: episode.duration)
                )
            }
            .frame(width: width, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("podcast.home.libraryShow")
    }
}

/// 资料库节目在首页上的封面:最新一集自己的封面。
struct HomeLibraryPodcastArtwork: View {
    let episode: Song
    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        CachedArtworkView(
            coverRef: episode.coverArtFileName, songID: episode.id, size: size, cornerRadius: cornerRadius,
            sourceID: episode.sourceID, filePath: episode.filePath, fileFormat: episode.fileFormat,
            placeholderIcon: "antenna.radiowaves.left.and.right"
        )
    }
}

/// 还没订任何播客、资料库里也没有节目时首页上的那张卡。
struct PodcastInviteCard: View {
    var action: () -> Void
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: ListeningSpace.podcast.systemImage)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 48, height: 48)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("podcast_invite_title")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("podcast_invite_message")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.pmPressable)
        .accessibilityIdentifier("podcast.home.invite")
    }
}

/// 首页筛到「播客」那一面:只有播客主页的正文,和有声书、电台那两面一样不摆发现键与「…」(#320)。
/// 发现、刷新、调整区块、播客设置在完整的播客页里,从「我的节目」右上角的「管理」进去(电台那一面同样如此)。
struct PodcastHomeFace: View {
    let navigation: PodcastNavigationModel
    let onManage: () -> Void

    var body: some View {
        PodcastLibraryContent(navigation: navigation, onManageShows: onManage)
    }
}
