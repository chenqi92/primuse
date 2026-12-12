import PrimuseKit
import SwiftUI

/// 首页区块标题右边那个「查看全部」的样子，所有区块共用一份，文字和样式不再各写各的。
/// iPhone、iPad 留灰（主题跟随封面时也不染成封面色）；Mac 首页用品牌色小字。
/// 外面套 `NavigationLink`、`PMScrollingButton` 时配 `.buttonStyle(.plain)`，免得按钮样式再染一遍色。
struct HomeSectionViewAllLabel: View {
    var body: some View {
        #if os(macOS)
        HStack(spacing: 3) {
            Text("home_section_view_all")
            Image(systemName: "chevron.right")
                .font(.system(size: 9.5, weight: .semibold))
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(PMColor.brand)
        .contentShape(Rectangle())
        #else
        HStack(spacing: 5) {
            Text("home_section_view_all")
            Image(systemName: "chevron.right").font(.caption)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
        #endif
    }
}
