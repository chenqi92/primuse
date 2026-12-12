#if os(iOS)
import PrimuseKit
import SwiftUI

/// 铺满的封面(台标)在预览里的画法:整宽、从屏幕顶端画到 `height`,直角,下沿渐隐;顶上垫一道淡底,
/// 把手画在封面上。音乐、播客、电台三屏共用,和播放页的铺满一个样子。
struct PreviewFullBleedArtwork<Artwork: View>: View {
    let width: CGFloat
    let height: CGFloat
    let topSafeArea: CGFloat
    let appearance: NowPlayingAppearance
    /// 电台台标不做顶部柔化,和播放页一样。
    var allowsTopSoftening = true
    @ViewBuilder let artwork: () -> Artwork

    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var topSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault

    @AppStorage(PlayerAppearancePreferences.fullBleedMiddleSofteningKey)
    private var middleSoftening = PlayerAppearancePreferences.fullBleedMiddleSofteningByDefault

    var body: some View {
        let softens = allowsTopSoftening && topSoftening
        ZStack(alignment: .top) {
            artwork()
                .frame(width: width, height: height)
                .clipped()
                .mask { FullBleedArtworkFadeMask(fraction: !allowsTopSoftening || middleSoftening ? FullBleedArtworkExtension.fadeFraction : 0) }

            // 播放页上是后台做好的模糊图;预览很小,直接把同一张封面模糊一下,高度、遮罩照播放页。
            if softens {
                artwork()
                    .frame(width: width, height: height)
                    .blur(radius: 8, opaque: true)
                    .clipped()
                    .frame(
                        height: min(height, FullBleedArtworkTopSoftening.height(topSafeArea: topSafeArea)),
                        alignment: .top
                    )
                    .clipped()
                    .mask { FullBleedArtworkTopSoftening.mask }
            }

            FullBleedTopChrome(topSafeArea: topSafeArea, appearance: appearance, softened: softens)
                .frame(height: min(height, FullBleedTopChrome.bandHeight(topSafeArea: topSafeArea)), alignment: .top)
                .clipped()
        }
        .frame(width: width, height: height, alignment: .top)
    }
}

/// 全屏封面在预览里的画法:封面等比铺满这块屏、按主体取景(和播放页同一份取景),下半部从歌名往上垫遮罩,
/// 顶上照铺满的样子垫淡底(开着顶部柔化时是模糊的封面)、把手画在封面上。只有音乐竖屏那一屏用。
struct PreviewFullScreenArtwork: View {
    let song: Song?
    let coverRevision: Int
    let size: CGSize
    /// 歌名上沿(铺满时封面那一块的下沿),这一块屏里的纵坐标。
    let contentTop: CGFloat
    let topSafeArea: CGFloat
    let appearance: NowPlayingAppearance

    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var topSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault
    @AppStorage(AppThemePreferences.ambientStrengthKey)
    private var ambientStrength = AppThemePreferences.defaultAmbientStrength
    @State private var analysis: FullScreenArtworkAnalysis.Keyed?

    private var cacheKey: String? {
        song.map { FullScreenArtworkAnalysis.cacheKey(song: $0, coverRevision: coverRevision) }
    }

    private var resolved: FullScreenArtworkAnalysis? {
        guard let song else { return nil }
        if let analysis, analysis.key == cacheKey { return analysis.value }
        return FullScreenArtworkAnalysis.cached(song: song, coverRevision: coverRevision)
    }

    var body: some View {
        let side = max(size.width, size.height)
        let offset = FullScreenArtworkAnalysis.contentOffset(in: CGRect(origin: .zero, size: size), analysis: resolved)
        let scrim = FullScreenArtworkScrim(backdrop: PlayerBackdropScrimPolicy.scrim(
            isLight: appearance.isLight,
            strength: AppThemePreferences.normalizedAmbientStrength(ambientStrength),
            usesIncreasedContrast: colorSchemeContrast == .increased,
            imageLuminance: resolved?.lowerLuminance
        ), isLight: appearance.isLight, lowerLuminance: resolved?.lowerLuminance)
        ZStack(alignment: .top) {
            artwork(side: side, offset: offset)
            FullScreenArtworkScrimGradient(
                contentTop: contentTop / max(size.height, 1),
                middle: CGFloat(scrim.middleOpacity),
                bottom: CGFloat(scrim.bottomOpacity),
                isLight: appearance.isLight
            )
            // 播放页上是后台做好的模糊图;预览很小,直接把同一张封面模糊一下,高度、遮罩照播放页。
            if topSoftening {
                artwork(side: side, offset: offset)
                    .blur(radius: 8, opaque: true)
                    .frame(height: min(size.height, FullBleedArtworkTopSoftening.height(topSafeArea: topSafeArea)), alignment: .top)
                    .clipped()
                    .mask { FullBleedArtworkTopSoftening.mask }
            }
            FullBleedTopChrome(topSafeArea: topSafeArea, appearance: appearance, softened: topSoftening)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .task(id: cacheKey) {
            guard let song, resolved == nil,
                  let loaded = await FullScreenArtworkAnalysis.load(song: song, coverRevision: coverRevision, sourceManager: sourceManager),
                  !Task.isCancelled else { return }
            analysis = .init(key: FullScreenArtworkAnalysis.cacheKey(song: song, coverRevision: coverRevision), value: loaded)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func artwork(side: CGFloat, offset: CGSize) -> some View {
        CachedArtworkView(
            coverRef: song?.coverArtFileName,
            songID: song?.id,
            size: side,
            cornerRadius: 0,
            sourceID: song?.sourceID,
            filePath: song?.filePath,
            fileFormat: song?.fileFormat,
            revisionToken: coverRevision
        )
        .frame(width: side, height: side)
        .offset(offset)
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}
#endif
