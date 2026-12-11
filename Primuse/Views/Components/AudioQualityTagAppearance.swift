import SwiftUI
import PrimuseKit

/// 播放页音质标签的底子。几种样式都很淡:底色最多两成多一点的同色,描边是半透明的细线,
/// 字和图标的颜色由调用方给(默认是时间数字那一灰阶)。
struct NowPlayingAudioTagBackground: ViewModifier {
    let style: NowPlayingAudioTagStyle
    let tint: Color

    static func horizontalPadding(for style: NowPlayingAudioTagStyle) -> CGFloat {
        switch style {
        case .plain: 2
        // 胶囊两头是半圆,多留一点才不显得字贴边。
        case .capsule: 7
        case .outlined, .filled, .gradient: 5
        }
    }

    func body(content: Content) -> some View {
        content
            .background { fill }
            .overlay { stroke }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
    }

    @ViewBuilder
    private var fill: some View {
        switch style {
        case .outlined:
            shape.fill(tint.opacity(0.08))
        case .filled:
            shape.fill(tint.opacity(0.16))
        case .capsule:
            Capsule(style: .continuous).fill(tint.opacity(0.2))
        case .gradient:
            shape.fill(LinearGradient(
                colors: [tint.opacity(0.24), tint.opacity(0.04)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        case .plain:
            Color.clear
        }
    }

    @ViewBuilder
    private var stroke: some View {
        switch style {
        case .outlined:
            shape.strokeBorder(tint.opacity(0.5), lineWidth: 0.75)
        case .gradient:
            shape.strokeBorder(
                LinearGradient(
                    colors: [tint.opacity(0.5), tint.opacity(0.1)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.75
            )
        case .filled, .capsule, .plain:
            EmptyView()
        }
    }
}

extension NowPlayingAudioTagTone {
    /// 各档的柔和色:无损偏蓝、Hi-Res 偏暖金、DSD 偏紫、杜比全景声偏青。
    private var hue: Color? {
        switch self {
        case .neutral: nil
        case .lossless: Color(red: 0.45, green: 0.68, blue: 0.95)
        case .hiRes: Color(red: 0.95, green: 0.74, blue: 0.38)
        case .dsd: Color(red: 0.73, green: 0.6, blue: 0.95)
        case .spatial: Color(red: 0.4, green: 0.8, blue: 0.76)
        }
    }

    /// 把这一档的颜色和 `tint`(时间数字那一灰阶,连同它的透明度)对半混:看得出是哪一档,
    /// 又压在播放页低饱和的灰里,不跳出来。
    func tinted(_ tint: Color) -> Color {
        guard let hue else { return tint }
        return tint.mix(with: hue, by: 0.55)
    }
}
