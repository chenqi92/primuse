import PrimuseKit
import SwiftUI

/// 常驻封面在大封面位与歌词小封面位之间移动。
///
/// 位置、边长、圆角、阴影是同一份动画数据，每一帧一起插值；圆角裁在缩放之前，
/// 外框和图片是同一层，不会出现外框先缩、图片后追上的情况。布局尺寸固定为绘制尺寸，
/// 移动途中只变换不重新排版。
///
/// 铺满的槽位(`contentFill` 为 1，不论长得方不方)和其它非方形槽位里，方封面和长方形封面都按长边盖满、居中裁；
/// 方槽位里长方形封面通过 artworkContentViewport 完整放入未遮挡区域，飞行途中两者间连续过渡。
/// 下沿与尾侧渐隐也在同一层里随位置一起插值，飞向歌词小封面途中渐隐慢慢收掉。
struct LyricsArtworkFlight: ViewModifier, Animatable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var shadow: LyricsArtworkShadow
    var bottomFade: CGFloat
    var trailingFade: CGFloat
    let renderSize: CGFloat
    var usesShadowSprite = false
    /// 目标槽位的圆角比例不随飞行插值，阴影只在换布局时重画。
    var shadowCornerRadius: CGFloat? = nil
    var topContentInset: CGFloat = 0
    /// 长方形封面盖满槽位的程度：铺满的封面位是 1，卡片与歌词小封面是 0，飞行途中跟着插值。
    var contentFill: CGFloat = 0
    /// 柔光卡片(见 `ArtworkCardSoftLook.swift`)：nil 时照经典画，这一层一点不变。
    var softCard: ArtworkCardSoftFlight? = nil
    /// 柔光画多少：卡片位 1，歌词小封面、铺满位 0，飞行途中插值，光晕、描边、羽化跟着收放。
    var cardEmphasis: CGFloat = 0

    nonisolated var animatableData: AnimatablePair<
        AnimatablePair<
            CGRect.AnimatableData,
            AnimatablePair<CGFloat, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>>
        >,
        AnimatablePair<Double, AnimatablePair<CGFloat, AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>>>
    > {
        get {
            AnimatablePair(
                AnimatablePair(
                    rect.animatableData,
                    AnimatablePair(cornerRadius, AnimatablePair(bottomFade, AnimatablePair(trailingFade, contentFill)))
                ),
                AnimatablePair(shadow.opacity, AnimatablePair(shadow.radius, AnimatablePair(shadow.y, AnimatablePair(topContentInset, cardEmphasis))))
            )
        }
        set {
            rect.animatableData = newValue.first.first
            cornerRadius = newValue.first.second.first
            bottomFade = newValue.first.second.second.first
            trailingFade = newValue.first.second.second.second.first
            contentFill = newValue.first.second.second.second.second
            shadow.opacity = newValue.second.first
            shadow.radius = newValue.second.second.first
            shadow.y = newValue.second.second.second.first
            topContentInset = newValue.second.second.second.second.first
            cardEmphasis = newValue.second.second.second.second.second
        }
    }

    func body(content: Content) -> some View {
        let scale = max(rect.width, rect.height, 1) / renderSize
        let visible = CGSize(width: max(rect.width, 0) / scale, height: max(rect.height, 0) / scale)
        let shadowScale = renderSize / 320
        let artworkViewport = CGRect(
            x: (renderSize - visible.width) / 2,
            y: (renderSize - visible.height) / 2 + topContentInset / scale,
            width: max(0, visible.width * (1 - trailingFade)),
            height: max(0, visible.height * (1 - bottomFade) - topContentInset / scale)
        )
        let visibleRect = CGRect(
            x: (renderSize - visible.width) / 2,
            y: (renderSize - visible.height) / 2,
            width: visible.width,
            height: visible.height
        )
        let clipped = content
            .environment(\.artworkContentViewport, artworkViewport)
            .environment(\.artworkContentFill, ArtworkContentFill(
                visibleRect: visibleRect,
                amount: ArtworkContentLayout.contentFillAmount(slotSize: visible, fullBleed: contentFill)
            ))
            .frame(width: renderSize, height: renderSize)
            .clipShape(LyricsArtworkClipShape(size: visible, cornerRadius: max(0, cornerRadius) / scale))
            .mask {
                // 下沿那道渐隐再被尾侧那道遮一次。不渐隐时两道都是实色：只改色值不改结构，
                // 飞行途中渐隐收到 0 时这一层不会被重建。
                Self.fadeGradient(bottomFade, startPoint: .top, endPoint: .bottom)
                    .mask { Self.fadeGradient(trailingFade, startPoint: .leading, endPoint: .trailing) }
                    .frame(width: visible.width, height: visible.height)
            }
        if let softCard {
            softCardBody(clipped, softCard: softCard, scale: scale, visible: visible)
        } else {
            clipped
                .background {
                    // 常驻封面的阴影用固定尺寸贴图一起缩放，往返歌词或文字稿时不重建模糊。
                    if usesShadowSprite {
                        Color.clear
                            .frame(width: renderSize, height: renderSize)
                            .modifier(LyricsCoverShadowSprite(
                                side: renderSize,
                                cornerRadius: shadowCornerRadius ?? max(0, cornerRadius) / scale,
                                shadow: .init(opacity: 1, radius: 20 * shadowScale, y: 8 * shadowScale)
                            ))
                            .opacity(max(0, shadow.opacity))
                    }
                }
                .scaleEffect(scale)
                .if(!usesShadowSprite) { view in
                    view.shadow(color: .black.opacity(max(0, shadow.opacity)), radius: max(0, shadow.radius), y: shadow.y)
                }
                .position(x: rect.midX, y: rect.midY)
                // 外层已经按矩形逐帧插值，内部缩放和裁切不能再分别追赶目标尺寸。
                .transaction { $0.animation = nil }
        }
    }

    /// 柔光卡片：黑色投影按 `cardEmphasis` 让给封面色光晕；边缘那一圈只在卡片位，飞向歌词小封面途中一起收掉；
    /// 浮动只挪封面本身(光晕不动)，流光沿边缘滑过，都只在停在卡片位、在播放时才动。光晕是现成的小图，跟着缩放走。
    private func softCardBody<Clipped: View>(
        _ clipped: Clipped, softCard: ArtworkCardSoftFlight, scale: CGFloat, visible: CGSize
    ) -> some View {
        let spec = ArtworkCardSoftLookSpec.spec(isLight: softCard.isLight)
        let emphasis = min(max(cardEmphasis, 0), 1)
        let shadowScale = renderSize / 320
        let corner = max(0, cornerRadius) / scale
        return clipped
            .overlay {
                ArtworkCardRim(cornerRadius: corner, lineWidth: CGFloat(spec.rimWidth) / scale, spec: spec,
                               sweeps: softCard.motion.sweeps && emphasis >= 1)
                    .frame(width: visible.width, height: visible.height)
                    .opacity(Double(emphasis))
            }
            .modifier(ArtworkCardFloat(
                isActive: softCard.motion.floats && emphasis >= 1,
                amplitude: CGFloat(spec.floatAmplitude) / scale,
                period: spec.floatPeriod
            ))
            .background {
                ArtworkCardGlowLayer(subject: softCard.subject, side: renderSize)
                    .equatable()
                    .opacity(Double(emphasis))
                Color.clear
                    .frame(width: renderSize, height: renderSize)
                    .modifier(LyricsCoverShadowSprite(
                        side: renderSize,
                        cornerRadius: shadowCornerRadius ?? corner,
                        shadow: .init(opacity: 1, radius: 20 * shadowScale, y: 8 * shadowScale)
                    ))
                    .opacity(ArtworkCardLookPolicy.classicShadowOpacity(shadow.opacity, emphasis: Double(emphasis)))
            }
            .scaleEffect(scale)
            .position(x: rect.midX, y: rect.midY)
            .transaction { $0.animation = nil }
    }

    /// 从 `startPoint` 一侧的实色到 `endPoint` 那头 `fraction` 那么长的一截渐隐。
    /// 渐隐那一截按 smoothstep 取五个点，起止两头都是平的，看不出从哪一行开始变淡。
    private static func fadeGradient(
        _ fraction: CGFloat,
        startPoint: UnitPoint,
        endPoint: UnitPoint
    ) -> LinearGradient {
        let fade = min(max(fraction, 0), 1)
        let fades = fade > 0.001
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 1 - fade),
                .init(color: .black.opacity(fades ? 0.844 : 1), location: 1 - fade * 0.75),
                .init(color: .black.opacity(fades ? 0.5 : 1), location: 1 - fade * 0.5),
                .init(color: .black.opacity(fades ? 0.156 : 1), location: 1 - fade * 0.25),
                .init(color: fades ? .clear : .black, location: 1),
            ],
            startPoint: startPoint,
            endPoint: endPoint
        )
    }
}

/// 方形卡片的内容尺寸不变，位移与缩放交给渲染层，不用逐帧更新封面子树的环境和遮罩。
struct LyricsArtworkCardFlight: ViewModifier {
    var rect: CGRect
    var cornerRadius: CGFloat
    var shadow: LyricsArtworkShadow
    var renderSize: CGFloat

    func body(content: Content) -> some View {
        let scale = max(rect.width, 1) / renderSize
        let shadowScale = renderSize / 320
        content
            .environment(\.artworkContentViewport, CGRect(x: 0, y: 0, width: renderSize, height: renderSize))
            .environment(\.artworkContentFill, nil)
            .transaction { $0.animation = nil }
            .frame(width: renderSize, height: renderSize)
            .clipShape(RoundedRectangle(cornerRadius: max(0, cornerRadius) / scale, style: .continuous))
            .background {
                Color.clear
                    .frame(width: renderSize, height: renderSize)
                    .modifier(LyricsCoverShadowSprite(
                        side: renderSize,
                        cornerRadius: 12 * shadowScale,
                        shadow: .init(opacity: 1, radius: 20 * shadowScale, y: 8 * shadowScale)
                    ))
                    .opacity(max(0, shadow.opacity))
            }
            .scaleEffect(scale)
            .position(x: rect.midX, y: rect.midY)
    }
}

struct LyricsArtworkMotion: ViewModifier {
    let flight: LyricsArtworkFlight
    let usesCompositorTransform: Bool

    func body(content: Content) -> some View {
        if usesCompositorTransform {
            content.modifier(LyricsArtworkCardFlight(
                rect: flight.rect, cornerRadius: flight.cornerRadius,
                shadow: flight.shadow, renderSize: flight.renderSize
            ))
        } else {
            content.modifier(flight)
        }
    }
}

/// 绘制尺寸那张方图里居中留下 `size` 那么大的圆角矩形。
private struct LyricsArtworkClipShape: Shape {
    var size: CGSize
    var cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let width = min(size.width, rect.width)
        let height = min(size.height, rect.height)
        let visible = CGRect(
            x: rect.midX - width / 2,
            y: rect.midY - height / 2,
            width: width,
            height: height
        )
        let radius = min(cornerRadius, width / 2, height / 2)
        return Path(roundedRect: visible, cornerRadius: max(radius, 0), style: .continuous)
    }
}
