#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 电视上来源类型的图标:有厂商图标时画真实图标(连续圆角方块 + 发丝描边),没有时
/// (协议类、本机来源或包里缺文件)画调用处原来的符号样子。手机端的 `brandTint` 不在电视目标里,
/// 所以退回的样子各处自己给。
struct TVSourceTypeIcon<Fallback: View>: View {
    let type: MusicSourceType?
    let size: CGFloat
    var isEnabled = true
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let type, let image = SourceBrandIconCatalog.image(for: type) {
            let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(shape)
                .overlay { shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 1) }
                .saturation(isEnabled ? 1 : 0)
                .opacity(isEnabled ? 1 : 0.55)
        } else {
            fallback()
        }
    }
}

extension TVSourceTypeIcon where Fallback == TVSourceSymbolTile {
    /// 退回时是符号放在一块圆角底色上 —— 源列表、设置、回收站、类型卡片原来的样子。
    init<Fill: ShapeStyle>(
        type: MusicSourceType?,
        symbol: String,
        size: CGFloat,
        glyphSize: CGFloat,
        cornerRadius: CGFloat,
        foreground: Color = .white,
        fill: Fill,
        isEnabled: Bool = true
    ) {
        let tile = TVSourceSymbolTile(
            symbol: symbol, size: size, glyphSize: glyphSize, cornerRadius: cornerRadius,
            foreground: foreground, fill: AnyShapeStyle(fill)
        )
        self.init(type: type, size: size, isEnabled: isEnabled) { tile }
    }
}

/// 没有厂商图标时的符号方块。
struct TVSourceSymbolTile: View {
    let symbol: String
    let size: CGFloat
    let glyphSize: CGFloat
    let cornerRadius: CGFloat
    let foreground: Color
    let fill: AnyShapeStyle

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: glyphSize, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: size, height: size)
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
#endif
