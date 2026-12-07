#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 音乐源页右栏最上面的远程访问(Palveni Connect)入口:在外面经家里的节点连到这些源。它只服务于音乐源,
/// 所以放在这里,不放在设置里。这里只占两行(标题、状态和一句话),把「在 Apple TV 上添加」和扫码直传的
/// 二维码留在第一屏;完整说明和开源仓库的地址在点开的远程访问页里。
struct TVPalveniConnectSourcesLabel: View {
    let isFocused: Bool

    /// 服务端和节点的开源仓库(部署说明也在那里)。电视打不开网页,远程访问页里直接写出这个地址。
    static let repository = "github.com/chenqi92/palveni-connect"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                Text(String(localized: "palveni_connect_sources_header"))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(TVPalveniConnectSettingsView.summary)
                    .tvFont(.caption)
                    .foregroundStyle(isFocused ? TVColor.onBrand.opacity(0.85) : TVColor.textMuted)
                    .lineLimit(1)
            }
            .tvFont(.meta, weight: .semibold)
            Text(String(localized: "palveni_connect_sources_tv_summary"))
                .tvFont(.caption)
                .foregroundStyle(isFocused ? TVColor.onBrand.opacity(0.85) : TVColor.textMuted)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(isFocused ? TVColor.onBrand : TVColor.text)
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isFocused ? TVColor.brand : TVColor.surface,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .tvFocusRing(isFocused, radius: 16, accent: TVColor.brand, scale: 1.02, lift: 0)
        .accessibilityElement(children: .combine)
    }
}
#endif
