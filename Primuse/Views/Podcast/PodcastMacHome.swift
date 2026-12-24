#if os(macOS)
import PrimuseKit
import SwiftUI

/// Mac 首页的「播客」:订阅里最近出的单集和资料库里的节目按日期并成一排。点单集放这一集(正在放就暂停),
/// 点节目进它的页面,「全部」切到侧栏的「播客」项。没有订阅、资料库里也没有节目时是一张去发现的卡片。
struct MacHomePodcastsStrip: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library

    private var store: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        let shelf = HomePodcastShelf(limit: 16, library: library)
        VStack(alignment: .leading, spacing: PMSpace.m) {
            HStack(alignment: .firstTextBaseline) {
                Text("home_section_podcasts")
                    .font(.system(size: 17, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(PMColor.text)
                Spacer()
                PMScrollingButton {
                    NotificationCenter.default.post(name: .primuseSelectSpokenWord, object: LibrarySection.podcasts)
                } label: {
                    HomeSectionViewAllLabel()
                }
            }

            if shelf.content == .invitation {
                PodcastInviteCard {
                    NotificationCenter.default.post(name: .primuseSelectSpokenWord, object: LibrarySection.podcasts)
                }
                .frame(maxWidth: 520, alignment: .leading)
            } else if shelf.cards.isEmpty {
                Text(shelf.content == .caughtUp ? "podcast_all_caught_up" : "podcast_refreshing")
                    .font(.system(size: 12.5))
                    .foregroundStyle(PMColor.textMuted)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: PMSpace.m16) {
                        ForEach(shelf.cards) { @Sendable card in LazyItemCell {
                            switch card {
                            case .episode(let episode, let continuing): tile(episode, continuing: continuing)
                            case .libraryShow(let show): tile(show)
                            }
                        } }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .pmAppearFade(.contentAppear)
        .background { HomePodcastShelfFollower() }
    }

    private func tile(_ episode: PodcastEpisode, continuing: [PodcastEpisode]) -> some View {
        let show = store.show(id: episode.showID)
        let isCurrent = player.currentSong?.id == episode.id
        return PMScrollingButton {
            if isCurrent {
                player.togglePlayPause()
            } else {
                PodcastPlaybackLauncher.play(episode, continuing: continuing, player: player) { _ in
                    NotificationCenter.default.post(name: .primuseSelectSpokenWord, object: LibrarySection.podcasts)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                PodcastArtwork(
                    episode: episode,
                    show: show,
                    size: MacHomeShelfCardMetrics.side,
                    cornerRadius: MacHomeShelfCardMetrics.cornerRadius
                )
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: isCurrent && player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(tint, in: Circle())
                            .padding(7)
                    }
                caption(showTitle: show?.title, title: episode.title, date: episode.publishedAt)
            }
            .frame(width: MacHomeShelfCardMetrics.side, alignment: .leading)
            .contentShape(Rectangle())
        }
        .pmScrollingHoverLift()
        .podcastEpisodeContextMenu(episode, continuing: continuing)
    }

    /// 一档资料库节目:最新那一集的封面、标题与日期,点了在首页的详情栈里打开它的页面。
    private func tile(_ show: HomeLibraryPodcastShow) -> some View {
        MacHomeDetailLink(libraryPodcastShowID: show.id) {
            VStack(alignment: .leading, spacing: 5) {
                HomeLibraryPodcastArtwork(
                    episode: show.newestEpisode,
                    size: MacHomeShelfCardMetrics.side,
                    cornerRadius: MacHomeShelfCardMetrics.cornerRadius
                )
                caption(showTitle: show.title, title: show.newestEpisode.title, date: show.newestDate)
            }
            .frame(width: MacHomeShelfCardMetrics.side, alignment: .leading)
            .contentShape(Rectangle())
        }
        .pmScrollingHoverLift()
        .accessibilityIdentifier("podcast.home.libraryShow")
    }

    @ViewBuilder
    private func caption(showTitle: String?, title: String, date: Date?) -> some View {
        if let showTitle {
            Text(verbatim: showTitle)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        Text(verbatim: title)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(PMColor.text)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
        if let date = PodcastFormat.date(date) {
            Text(verbatim: date)
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textMuted)
        }
    }
}

extension HomeFreeformBuiltinDestination {
    /// 自由首页「查看全部」在 Mac 上落到侧栏的哪一项。首页自己有整页的由首页处理;播客以外的别的几类现在没有去处,点了不动。
    @MainActor
    func selectMacSidebarSection() {
        guard self == .podcasts else { return }
        NotificationCenter.default.post(name: .primuseSelectSpokenWord, object: LibrarySection.podcasts)
    }
}
#endif
