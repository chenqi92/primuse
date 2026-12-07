import SwiftUI

extension MediaZoomSourceShape {
    /// 圆形转场源的裁剪圆角：正好是自身较短边的一半。
    /// 转场源的裁剪只收圆角矩形，而且这个裁剪平时也画在源视图上；圆角大过半边（例如写成 999）时，
    /// 系统算出的裁剪路径是空的，头像在列表里整块不显示。所以圆角必须按实际边长给，不能写一个「足够大」的数。
    static func circleClipRadius(for size: CGSize) -> CGFloat {
        max(0, min(size.width, size.height)) / 2
    }
}

#if os(iOS)
/// 圆形头像的缩放转场源：量出自身尺寸再给裁剪圆角，详情页从这个圆飞出、缩回这个圆。
/// 只量尺寸，不量位置，列表滚动时不会触发；量到之前圆角是 0（方形裁剪），内容本身已经是圆的，看不出差别。
struct MediaZoomCircleSourceModifier: ViewModifier {
    let transitionID: MediaZoomTransitionID
    let namespace: Namespace.ID
    @State private var clipRadius: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .matchedTransitionSource(id: transitionID, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: clipRadius, style: .circular))
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                MediaZoomSourceShape.circleClipRadius(for: proxy.size)
            } action: { radius in
                clipRadius = radius
            }
    }
}
#endif
