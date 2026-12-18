import SwiftUI
import PrimuseKit

private struct ArtworkContentViewportKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

/// 播放页封面槽位露出来的那一块,以及长方形封面要盖满它的程度(0 整张放进去,1 盖满)。
struct ArtworkContentFill: Equatable {
    var visibleRect: CGRect
    var amount: CGFloat
}

private struct ArtworkContentFillKey: EnvironmentKey {
    static let defaultValue: ArtworkContentFill? = nil
}

extension EnvironmentValues {
    var artworkContentViewport: CGRect? {
        get { self[ArtworkContentViewportKey.self] }
        set { self[ArtworkContentViewportKey.self] = newValue }
    }

    var artworkContentFill: ArtworkContentFill? {
        get { self[ArtworkContentFillKey.self] }
        set { self[ArtworkContentFillKey.self] = newValue }
    }
}

/// Keep rectangular covers intact, including animated frames and uploaded album art.
/// The player supplies the unobscured portion of its moving artwork layer.
struct UncroppedArtwork<Content: View>: View {
    let image: PlatformImage
    @ViewBuilder var content: () -> Content
    @Environment(\.artworkContentViewport) private var viewport
    @Environment(\.artworkContentFill) private var fill

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            // 播放页方框里给的视口避开顶部控件和渐隐,整张放进去;别处方框里短边太窄时放大一些。
            let whole = viewport.map { ArtworkContentLayout.fittedRect(imageSize: image.size, in: $0) }
                ?? ArtworkContentLayout.displayRect(imageSize: image.size, in: bounds)
            // 「铺满」的槽位不是方的:长方形封面和方封面一样盖满整块、两头裁,
            // 不然铺满时正中间只剩一个小长方形,四周全是模糊底。
            let fitted = fill.map {
                ArtworkContentLayout.interpolate(
                    from: whole,
                    to: ArtworkContentLayout.filledRect(imageSize: image.size, in: $0.visibleRect),
                    fraction: $0.amount
                )
            } ?? whole
            Color.clear
                .overlay {
                    Image(platformImage: image).renderingMode(.original).resizable().scaledToFill()
                }
                .clipped()
                .blur(radius: max(6, min(geometry.size.width, geometry.size.height) * 0.08), opaque: true)
                .overlay(Color.black.opacity(0.16))
                // drawingGroup 的离屏纹理在 UIKit 宿主缩放时会缺块，合成分组能保留完整补边。
                .compositingGroup()
                .overlay(alignment: .topLeading) {
                    content()
                        .frame(width: fitted.width, height: fitted.height)
                        .clipped()
                        .position(x: fitted.midX, y: fitted.midY)
                }
                .clipped()
        }
    }
}

/// 动态封面的画面(视频、首帧)在播放页封面层里的摆法。方框里照旧铺满整个框;全屏、铺满这类竖长的槽位里,
/// 竖版(3:4)的画面按自己的比例铺满看得见的那一块(`ArtworkContentFill.visibleRect`):整个高度都留着、
/// 只裁两侧,不先裁成方的再裁两侧。飞向歌词小封面途中两种摆法跟着 `amount` 连续过渡;
/// 两头的框都盖得住看得见的那一块,中间插出来的也盖得住,不露底。
struct ArtworkContentFillFrame<Content: View>: View {
    let contentSize: CGSize
    let content: Content
    @Environment(\.artworkContentFill) private var fill

    var body: some View {
        if let fill, ArtworkContentLayout.isRectangular(contentSize) {
            GeometryReader { geometry in
                let rect = ArtworkContentLayout.interpolate(
                    from: ArtworkContentLayout.filledRect(imageSize: contentSize, in: CGRect(origin: .zero, size: geometry.size)),
                    to: ArtworkContentLayout.filledRect(imageSize: contentSize, in: fill.visibleRect),
                    fraction: fill.amount
                )
                content
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
            .clipped()
        } else {
            content
        }
    }
}
