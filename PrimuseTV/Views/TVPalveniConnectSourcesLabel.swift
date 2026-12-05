#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 音乐源页右侧的 Palveni Connect 入口:在外面经家里的节点连到这些源。它只服务于音乐源,所以放在这里,
/// 不放在设置里。电视打不开网页,开源仓库的地址直接写在说明下面。
struct TVPalveniConnectSourcesLabel: View {
    let isFocused: Bool

    /// 服务端和节点的开源仓库(部署说明也在那里);设置页里没有数据中转额度时的说明也写它。
    static let repository = "github.com/chenqi92/palveni-connect"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                Text(String(localized: "palveni_connect_title"))
                Spacer(minLength: 8)
                Text(TVPalveniConnectSettingsView.summary)
                    .tvFont(.caption)
                    .foregroundStyle(isFocused ? TVColor.onBrand.opacity(0.85) : TVColor.textMuted)
                    .lineLimit(1)
            }
            .tvFont(.meta, weight: .semibold)
            Text(String(localized: "palveni_connect_sources_footer") + "\n" + Self.repository)
                .tvFont(.caption)
                .foregroundStyle(isFocused ? TVColor.onBrand.opacity(0.85) : TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(isFocused ? TVColor.onBrand : TVColor.text)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isFocused ? TVColor.brand : TVColor.surface,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .tvFocusRing(isFocused, radius: 16, accent: TVColor.brand, scale: 1.02, lift: 0)
    }
}
#endif
