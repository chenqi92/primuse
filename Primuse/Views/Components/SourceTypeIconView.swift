import PrimuseKit
import SwiftUI

/// 来源在界面上的状态，决定图标怎么暗下去。
enum SourceTypeIconState {
    case normal
    /// 源已停用：品牌图标去色变淡，符号方块变灰。
    case disabled
    /// 手动离线：品牌图标压低饱和度并挂一个离线角标，符号方块变橙。
    case offline
}

/// 来源类型的图标。有厂商图标（`SourceBrandIconCatalog`）时画真实图标，裁成连续圆角方块、
/// 加一圈发丝描边；没有（协议类、本机）或包里缺文件时画调用处原来的样子（`fallback`）。
/// 「添加音乐源」列表、音乐源卡片、详情页头部等看得见来源身份的地方都用它；
/// 菜单、工具栏、`Label(systemImage:)` 里的小符号照旧用 SF Symbol。
struct SourceTypeIcon<Fallback: View>: View {
    let type: MusicSourceType?
    let size: CGFloat
    var state: SourceTypeIconState = .normal
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let type, let image = SourceBrandIconCatalog.image(for: type) {
            SourceBrandIconImage(image: image, size: size, state: state)
        } else {
            fallback()
        }
    }
}

extension SourceTypeIcon where Fallback == SourceTypeSymbolTile {
    /// 退回时是白色符号放在品牌色方块上（停用灰、离线橙）—— 卡片与类型列表原来的样子。
    init(
        type: MusicSourceType,
        size: CGFloat,
        glyph: Font,
        cornerRadius: CGFloat,
        state: SourceTypeIconState = .normal,
        gradient: Bool = true
    ) {
        self.init(type: type, size: size, state: state) {
            SourceTypeSymbolTile(
                type: type, size: size, glyph: glyph, cornerRadius: cornerRadius,
                state: state, gradient: gradient
            )
        }
    }
}

/// 没有厂商图标时的符号方块。
struct SourceTypeSymbolTile: View {
    let type: MusicSourceType
    let size: CGFloat
    let glyph: Font
    let cornerRadius: CGFloat
    let state: SourceTypeIconState
    let gradient: Bool

    var body: some View {
        Image(systemName: type.iconName)
            .font(glyph)
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var fill: AnyShapeStyle {
        let color: Color = switch state {
        case .normal: type.brandTint
        case .disabled: .gray
        case .offline: .orange
        }
        return gradient ? AnyShapeStyle(color.gradient) : AnyShapeStyle(color)
    }
}

/// 厂商图标本身：256 px 的满版方图缩到 `size`，按 iOS 应用图标的比例（边长的 22.37%）
/// 裁成连续圆角，加 0.5 pt 发丝描边，浅色底上也看得出边。
private struct SourceBrandIconImage: View {
    let image: CGImage
    let size: CGFloat
    let state: SourceTypeIconState

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) }
            .saturation(saturation)
            .opacity(state == .disabled ? 0.55 : 1)
            .overlay(alignment: .bottomTrailing) {
                if state == .offline {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: max(7, size * 0.2), weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: size * 0.42, height: size * 0.42)
                        .background(Color.orange, in: Circle())
                        .offset(x: size * 0.1, y: size * 0.1)
                }
            }
    }

    private var saturation: Double {
        switch state {
        case .normal: 1
        case .disabled: 0
        case .offline: 0.35
        }
    }
}
