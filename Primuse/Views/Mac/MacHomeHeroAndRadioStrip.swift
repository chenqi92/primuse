#if os(macOS)
import PrimuseKit
import SwiftUI

/// macOS 首页曲库目录快照读取失败后的退避重试策略（与专辑/艺人/发行日期目录页统一）。
enum MacHomeCatalogRetryPolicy {
    static let retryDelays: [Duration] = AlbumGridCatalogKey.retryDelays

    static func nextRetryDelay(failureCount: Int, delays: [Duration] = retryDelays) -> Duration? {
        guard failureCount > 0, failureCount <= delays.count else { return nil }
        return delays[failureCount - 1]
    }

    static func hasGivenUp(failureCount: Int, delays: [Duration] = retryDelays) -> Bool {
        failureCount > delays.count
    }
}

/// 隔离情景推荐专辑主卡的观察边界，并在后台线程按 id 从目录解析推荐专辑，
/// 避免 `MacHomeView.body` 订阅 `visibleAlbumsRevision` 或在主线程同步查 SQLite。
struct MacHomeHeroOrAlbumPick<FallbackHero: View>: View {
    let showAlbumPick: Bool
    let hasContent: Bool
    let onShuffleLibrary: () -> Void
    @ViewBuilder let fallbackHero: () -> FallbackHero

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @State private var resolvedAlbum: Album?
    @State private var resolvedAlbumID: String?

    private struct ResolveKey: Equatable {
        let albumID: String?
        let revision: Int
        let catalogReadable: Bool
    }

    var body: some View {
        let picks = AlbumRecommendationService.shared
        let pick = showAlbumPick && hasContent ? picks.currentPick : nil
        let resolveKey = ResolveKey(
            albumID: pick?.albumID,
            revision: picks.revision,
            catalogReadable: library.catalogHost?.revisions.isReadable ?? library.isReady
        )

        Group {
            if let pick,
               let moment = picks.moment,
               resolvedAlbumID == pick.albumID,
               let album = resolvedAlbum {
                MacHomeAlbumPickHero(
                    pick: pick,
                    album: album,
                    moment: moment,
                    canShowAnother: picks.canShowAnother,
                    onPlay: { playAlbumPick(pick.albumID) },
                    onPlayNext: { player.insertNextInQueue(picks.songsInTrackOrder(albumID: pick.albumID, library: library)) },
                    onAddToQueue: { player.appendToQueue(picks.songsInTrackOrder(albumID: pick.albumID, library: library)) },
                    onAnother: { pmWithAnimation(.contentAppear) { picks.showAnother() } },
                    onDismiss: { pmWithAnimation(.contentAppear) { picks.dismiss(albumID: pick.albumID) } },
                    onShuffleLibrary: onShuffleLibrary
                )
                .pmAppearFade(.contentAppear)
            } else {
                fallbackHero()
                    .pmAppearFade(.contentAppear)
            }
        }
        .task(id: resolveKey) {
            await resolveHeroAlbum(albumID: resolveKey.albumID)
        }
    }

    private func resolveHeroAlbum(albumID: String?) async {
        guard let albumID else {
            if resolvedAlbum != nil || resolvedAlbumID != nil {
                resolvedAlbum = nil
                resolvedAlbumID = nil
            }
            return
        }
        if let reader = library.readableCatalogReader {
            let album: Album? = try? await reader.read { catalog in
                try catalog.visibleAlbum(id: albumID)
            }
            guard !Task.isCancelled else { return }
            resolvedAlbum = album
            resolvedAlbumID = album != nil ? albumID : nil
            return
        }
        if library.catalogHost == nil, library.isReady {
            let album = library.visibleAlbum(id: albumID)
            resolvedAlbum = album
            resolvedAlbumID = album != nil ? albumID : nil
        } else {
            resolvedAlbum = nil
            resolvedAlbumID = nil
        }
    }

    /// 整张播放：按碟号、轨号的原曲序排队，随机先关掉。
    private func playAlbumPick(_ albumID: String) {
        let songs = AlbumRecommendationService.shared
            .songsInTrackOrder(albumID: albumID, library: library)
            .skippingDisliked(library.dislikedSongIDs)
        guard !songs.isEmpty else { return }
        player.shuffleEnabled = false
        Task { await player.play(queue: songs, startingAt: 0, recentItem: .init(kind: .album, entityID: albumID)) }
    }
}

/// 隔离正在收听的电台条，把 `player.isLiveRadio` / `isPlaying` / `radioMetadataTitle` 观察限制在独立子视图内，
/// 避免电台曲目更新或播放态变化令整页 `MacHomeView.body` 失效重建。
struct MacHomeRadioNowPlayingStrip: View {
    let showRadio: Bool
    let onToggleRadio: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if showRadio,
           player.isLiveRadio,
           let station = player.currentRadioStation {
            strip(station)
                .pmAppearFade(.contentAppear)
        }
    }

    private func strip(_ station: RadioStation) -> some View {
        let isActive = player.isPlaying || player.isLoading

        return HStack(spacing: PMSpace.m14) {
            PMScrollingButton {
                NotificationCenter.default.post(name: .primuseSelectRadio, object: nil)
            } label: {
                HStack(spacing: PMSpace.m14) {
                    RadioStationArtworkContent(station: station, decodeSize: 54)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: PMRadius.m10, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isActive ? Color.red : PMColor.textFaint)
                                .frame(width: 6, height: 6)
                            Text("radio_live")
                                .font(.system(size: 10.5, weight: .bold))
                                .tracking(0.5)
                                .foregroundStyle(isActive ? PMColor.brand : PMColor.textMuted)
                        }

                        Text(station.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                            .lineLimit(1)

                        Text(player.radioMetadataTitle ?? station.playbackSubtitle)
                            .font(PMFont.caption)
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                    }
                }
                .contentShape(.rect)
            }

            Spacer(minLength: PMSpace.m)

            PMScrollingButton {
                NotificationCenter.default.post(name: .primuseSelectRadio, object: nil)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 30, height: 30)
                    .background(PMColor.glassBtn, in: Circle())
            }
            .pmScrollingHelp(Text("home_section_view_all"))
            .accessibilityLabel(Text("home_section_view_all"))

            PMScrollingButton {
                onToggleRadio(station)
            } label: {
                Image(systemName: isActive ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(PMColor.brand, in: Circle())
            }
            .pmScrollingHelp(Text(isActive ? "pause" : "play"))
            .accessibilityLabel(Text(isActive ? "pause" : "play"))
        }
        .padding(PMSpace.m14)
        .pmCard(cornerRadius: PMRadius.l14, overOpaqueBackground: true)
        .overlay {
            RoundedRectangle(cornerRadius: PMRadius.l14, style: .continuous)
                .strokeBorder(PMColor.brand.opacity(0.35), lineWidth: 1)
        }
    }
}
#endif
