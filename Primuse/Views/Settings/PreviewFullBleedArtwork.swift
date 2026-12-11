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
#endif
