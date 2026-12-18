#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 「继续收听」的大卡:封面、节目名、这一集、剩余时长、进度和「继续」。
struct TVPodcastContinueCard: View {
    let episode: PodcastEpisode
    let show: PodcastShow
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        let state = PodcastStore.shared.state(for: episode)
        TVFocusButton(
            radius: TVRadius.card, scale: 1.03, lift: 0, action: action,
            focusBinding: focusBinding, focusID: focusID
        ) { focused in
            HStack(alignment: .center, spacing: 28) {
                TVPodcastArtwork(url: episode.artworkURL ?? show.artworkURL, side: 220)
                VStack(alignment: .leading, spacing: 10) {
                    Text(show.title).tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.podcastSpace)
                        .lineLimit(1)
                    Text(episode.title).tvFont(.cardTitle)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(3)
                    Spacer(minLength: 0)
                    if let fraction = TVPodcastText.fraction(episode, state: state) {
                        TVPodcastProgressBar(fraction: fraction)
                    }
                    HStack(spacing: 16) {
                        Label(String(localized: "podcast_continue"), systemImage: "play.fill")
                            .tvFont(.caption, weight: .semibold)
                            .foregroundStyle(focused ? TVColor.onBrand : TVColor.podcastSpace)
                            .padding(.horizontal, 20).padding(.vertical, 8)
                            .background(
                                focused ? AnyShapeStyle(TVColor.podcastSpace)
                                        : AnyShapeStyle(TVColor.podcastSpace.opacity(0.14)),
                                in: Capsule()
                            )
                        Text(TVPodcastText.meta(episode, state: state)).tvFont(.meta)
                            .foregroundStyle(TVColor.textFaint)
                            .lineLimit(1)
                    }
                }
                .frame(width: 440, height: 220, alignment: .leading)
            }
            .padding(22)
            .background(focused ? TVColor.surfaceStrong : TVColor.card,
                        in: RoundedRectangle(cornerRadius: TVRadius.card, style: .continuous))
        }
        .accessibilityElement(children: .combine)
    }
}

/// 「最新单集」里的一集:封面使用系统 `.card` 视差，标题与进度置于下方。
struct TVPodcastEpisodeCard: View {
    let episode: PodcastEpisode
    let show: PodcastShow?
    var width: CGFloat = 280
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        let state = PodcastStore.shared.state(for: episode)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                TVPodcastArtwork(url: episode.artworkURL ?? show?.artworkURL, side: width)
                    .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))

            VStack(alignment: .leading, spacing: 6) {
                if let fraction = TVPodcastText.fraction(episode, state: state) {
                    TVPodcastProgressBar(fraction: fraction)
                        .padding(.bottom, 4)
                }
                if let show {
                    Text(show.title).tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.podcastSpace)
                        .lineLimit(1)
                }
                Text(episode.title).tvFont(.rowTitle, weight: .semibold)
                    .foregroundStyle(state.isFinished ? TVColor.textFaint : TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(TVPodcastText.meta(episode, state: state)).tvFont(.meta)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .padding(.top, TVPodcastCardLayout.captionTopPadding(forArtworkWidth: width)).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// 喜欢的本地节目单集(自己的文件标成播客):排法同订阅单集卡,封面用系统 `.card` 视差。
struct TVLocalPodcastEpisodeCard: View {
    let song: Song
    let title: String
    var width: CGFloat = 280
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    private var showTitle: String? {
        let album = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !album.isEmpty { return album }
        let artist = song.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return artist.isEmpty ? nil : artist
    }

    var body: some View {
        let stored = SpokenWordStore.shared.position(forSongID: song.id)
        let finished = SpokenWordStore.shared.finishedDate(forSongID: song.id) != nil
        let total = (stored?.duration ?? 0) > 0 ? (stored?.duration ?? 0) : song.duration
        let position = stored?.position ?? 0
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                TVArtworkView(
                    coverKey: song.albumID ?? song.id,
                    artist: song.artistName ?? "",
                    album: song.albumTitle ?? "",
                    songID: song.id,
                    coverRef: song.coverArtFileName,
                    tint: TVColor.podcastSpace,
                    tint2: .black,
                    glyph: TVLibraryTint.glyph(showTitle ?? title),
                    placeholderKind: .podcast,
                    size: width
                )
                .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))
            .tvFocusedSpeculativeWarmStart(dwellMilliseconds: 400) { _ in song.id }

            VStack(alignment: .leading, spacing: 6) {
                if !finished, position > 0, total > position {
                    TVPodcastProgressBar(fraction: position / total)
                        .padding(.bottom, 4)
                }
                if let showTitle {
                    Text(showTitle).tvFont(.meta, weight: .semibold)
                        .foregroundStyle(TVColor.podcastSpace)
                        .lineLimit(1)
                }
                Text(title).tvFont(.rowTitle, weight: .semibold)
                    .foregroundStyle(finished ? TVColor.textFaint : TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(meta(finished: finished, position: position, total: total)).tvFont(.meta)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .padding(.top, TVPodcastCardLayout.captionTopPadding(forArtworkWidth: width)).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func meta(finished: Bool, position: Double, total: Double) -> String {
        if finished { return String(localized: "podcast_played") }
        if position > 0, total > position { return PodcastFormat.remaining(total - position) }
        return PodcastFormat.duration(total) ?? ""
    }
}

/// 「我的节目」里的一档:封面用系统 `.card` 视差。
struct TVPodcastShowCard: View {
    let show: PodcastShow
    let width: CGFloat
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        let newCount = PodcastStore.shared.newEpisodeCount(showID: show.id)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                TVPodcastArtwork(url: show.artworkURL, side: width)
                    .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))

            VStack(alignment: .leading, spacing: 6) {
                Text(show.title).tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                if newCount > 0 {
                    Text(String(format: String(localized: "podcast_new_episodes_count %lld"), newCount))
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.podcastSpace)
                        .lineLimit(1)
                } else {
                    Text(show.author ?? " ").tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                        .lineLimit(1)
                }
            }
            .padding(.top, TVPodcastCardLayout.captionTopPadding(forArtworkWidth: width)).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// 目录(热门榜、搜索结果)里的一档节目;封面用系统 `.card` 视差。
struct TVPodcastDirectoryCard: View {
    let show: PodcastDirectoryShow
    let width: CGFloat
    var rank: Int?
    var action: () -> Void

    var body: some View {
        let subscribed = PodcastStore.shared.subscribedShow(directoryID: show.id) != nil
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                TVPodcastArtwork(url: show.artworkURL, side: width)
                    .overlay(alignment: .topLeading) {
                        if let rank {
                            Text(verbatim: "\(rank)")
                                .tvFont(.caption, weight: .bold, design: .rounded)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12).padding(.vertical, 4)
                                .background(.black.opacity(0.55), in: Capsule())
                                .padding(10)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)

            VStack(alignment: .leading, spacing: 6) {
                Text(show.title).tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                if subscribed {
                    Label(String(localized: "podcast_subscribed"), systemImage: "checkmark")
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.podcastSpace)
                        .lineLimit(1)
                } else {
                    Text(show.author ?? " ").tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint)
                        .lineLimit(1)
                }
            }
            .padding(.top, TVPodcastCardLayout.captionTopPadding(forArtworkWidth: width)).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

enum TVPodcastCardLayout {
    /// 系统 `.card` 聚焦时会向下放大并产生视差倾角，按卡片宽度预留足够间距以免盖住标题。
    static func captionTopPadding(forArtworkWidth width: CGFloat) -> CGFloat {
        max(24, (width * 0.085).rounded(.up))
    }
}
#endif
