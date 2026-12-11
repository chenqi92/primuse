import PrimuseKit
import SwiftUI

#if os(iOS)
/// 播放页没打开时先把背景图备好。播放页是点迷你条才挂载的，宿主要等入场动画结束才开始读图，
/// 第一次展开（以及换歌后再展开）整个入场露的都是底下的色场。这里按宿主会算出的同一份请求
/// 提前准备，展开时拿到的就是现成的那张。
///
/// 专辑封底要列音乐源目录、下载原图，只用已经在内存里的，不为它发请求。
struct PlayerBackdropPrewarmer: View {
    var isActive = true
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerAppearancePreferences.fullBleedMiddleSofteningKey)
    private var middleSoftening = PlayerAppearancePreferences.fullBleedMiddleSofteningByDefault
    @State private var store = PlayerBackdropSettingsStore.shared
    @State private var resolver = PlayerBackdropResolver.shared
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.podcastArtworkStyleKey)
    private var podcastArtworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var fullBleedTopSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault
    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var cardLookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue

    private struct PrewarmKey: Equatable {
        let request: PlayerBackdropResolver.Request
        let isSceneActive: Bool
    }

    /// 铺满封面下面那截延伸（`FullBleedArtworkExtension`）也提前备好。
    private struct ExtensionKey: Equatable {
        let cacheKey: String?
        let isSceneActive: Bool
    }

    var body: some View {
        let mode = PlayerBackdropSettingsStore.mode(for: player.currentSong, isLiveRadio: player.isLiveRadio)
        let settings = store.settings(for: mode)
        let source = settings.effectiveSource(hasCustomImages: store.hasCustomImages)
        let song = player.isLiveRadio ? nil : player.currentSong

        // 和播放页一样铺满整个窗口，算出的像素档位才对得上。
        GeometryReader { geometry in
            let longSide = Double(max(geometry.size.width, geometry.size.height) * displayScale)
            let request = PlayerBackdropResolver.Request(
                source: source,
                rotation: settings.rotation,
                step: resolver.rotation.step,
                song: song,
                customImageIDs: store.customImageIDs,
                maxPixel: PlayerBackdropPixelPolicy.storagePixel(forDisplayLongSide: longSide),
                allowsLoading: source != .albumBack
            )
            Color.clear
                .onChange(
                    of: PrewarmKey(request: request, isSceneActive: isActive && scenePhase == .active),
                    initial: true
                ) { _, key in
                    // 退到后台连播时不跟着每首歌解图，回到前台再补。
                    guard key.isSceneActive else { return }
                    resolver.update(key.request, sourceManager: sourceManager, sourcesStore: sourcesStore)
                }
        }
        .ignoresSafeArea()
        // 按歌轮播要先记下换了歌，备好的才是展开后宿主要的那一张。
        .onChange(of: song?.id, initial: true) { _, songID in
            resolver.observeSong(songID, rotation: settings.rotation)
        }
        .task(id: extensionKey(song: song, source: source)) {
            guard let song, extensionKey(song: song, source: source).isSceneActive else { return }
            _ = await FullBleedArtworkExtensionImages.load(
                song: song,
                coverRevision: player.coverRevision,
                sourceManager: sourceManager,
                aspectRatio: 1 / NowPlayingView.fullBleedArtworkMaxAspect
            )
        }
        // 顶部柔化那张模糊封面同样提前备好，展开时顶上不会晚一拍才淡入。它不看背景选的是什么。
        .task(id: topSofteningKey(song: song)) {
            guard let song, topSofteningKey(song: song).isSceneActive else { return }
            _ = await FullBleedTopSofteningImage.load(
                song: song,
                coverRevision: player.coverRevision,
                sourceManager: sourceManager
            )
        }
        // 柔光卡片封面底下那团光晕(一张 48 像素的小图)也提前备好,展开时和封面一起出现。
        .task(id: cardGlowKey(song: song)) {
            guard cardGlowKey(song: song).isSceneActive,
                  let subject = ArtworkCardGlowSubject(song: song, coverRevision: player.coverRevision) else { return }
            _ = await ArtworkCardGlowLoader.load(subject, sourceManager: sourceManager)
        }
        // 全屏封面按主体取景,这一首和接下来那首也提前算好。
        .modifier(FullScreenArtworkPrewarm(song: song, isActive: isActive))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 柔光样式、卡片封面(没选铺满)、不是 MV 时才用得上;有声书的书封不画光晕,播客单集照画。
    private func cardGlowKey(song: Song?) -> ExtensionKey {
        let isBook = song.map { SpokenWordStore.shared.isSpokenWord($0) && !SpokenWordStore.shared.isPodcast($0) && !PodcastPlaybackSong.isEpisode($0) } ?? true
        let applies = NowPlayingArtworkCardLook(storedValue: cardLookRawValue) == .soft
            && !usesFullBleedArtwork(song: song) && !player.isMusicVideoPlaybackActive && !isBook
        let subject = applies ? ArtworkCardGlowSubject(song: song, coverRevision: player.coverRevision) : nil
        return ExtensionKey(cacheKey: subject?.cacheKey, isSceneActive: isActive && subject != nil && scenePhase == .active)
    }

    /// 只有 iPhone 选了铺满封面、背景是封面取色时才用得上；电台的台标和 MV 不铺这一截，也不备。
    /// 播客单集看播客那一页选的样式。音乐选了全屏时竖屏封面铺满整页，没有这一截。
    private func extensionKey(song: Song?, source: PlayerBackdropSource) -> ExtensionKey {
        let applies = usesFullBleedArtwork(song: song) && middleSoftening && source == .coverAmbient
            && !usesFullScreenArtwork(song: song)
        return ExtensionKey(
            cacheKey: applies ? song.map {
                FullBleedArtworkExtensionImages.cacheKey(song: $0, coverRevision: player.coverRevision, aspectRatio: 1 / NowPlayingView.fullBleedArtworkMaxAspect)
            } : nil,
            isSceneActive: isActive && applies && scenePhase == .active
        )
    }

    private func topSofteningKey(song: Song?) -> ExtensionKey {
        let applies = usesFullBleedArtwork(song: song) && fullBleedTopSoftening
        return ExtensionKey(
            cacheKey: applies ? song.map {
                FullBleedTopSofteningImage.cacheKey(song: $0, coverRevision: player.coverRevision)
            } : nil,
            isSceneActive: isActive && applies && scenePhase == .active
        )
    }

    private func usesFullBleedArtwork(song: Song?) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone
            && PlayerAppearancePreferences.artworkStyle(
                rawValue: isPodcast(song) ? podcastArtworkStyleRawValue : artworkStyleRawValue
            ).bleeds
            && !player.isMusicVideoPlaybackActive
    }

    private func usesFullScreenArtwork(song: Song?) -> Bool {
        !isPodcast(song) && PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue) == .fullScreen
    }

    private func isPodcast(_ song: Song?) -> Bool {
        song.map { PodcastPlaybackSong.isEpisode($0) || SpokenWordStore.shared.isPodcast($0) } ?? false
    }
}
#endif
