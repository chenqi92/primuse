import PrimuseKit
import SwiftUI

/// 源列表里「这个地址上的不是之前那台服务器」。源的行按下是启用 / 停用，所以提示单独占
/// 一张能聚焦的卡片；按下给两个选择：信任这台服务器，或者保持不连接。没有要处理的就不占位置。
struct TVServerIdentityNoticeCard: View {
    let sourceID: String

    @State private var reviewing: ServerIdentityNotice?

    var body: some View {
        if let notice = ServerIdentityNoticeBoard.shared.notices(for: sourceID).first {
            TVFocusButton(radius: TVRadius.card, scale: 1.0, lift: 0, action: { reviewing = notice }) { focused in
                HStack(alignment: .top, spacing: 18) {
                    Image(systemName: "exclamationmark.shield")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(TVColor.warn)
                        .frame(width: 46)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: ServerIdentityNoticeText.title)
                            .tvFont(.rowTitle).foregroundStyle(TVColor.text)
                        Text(verbatim: ServerIdentityNoticeText.message(notice))
                            .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: ServerIdentityNoticeText.choose)
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(TVColor.warn)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 22).padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(focused ? TVColor.surfaceStrong : TVColor.card)
            }
            .accessibilityIdentifier("tv.sources.serverIdentityNotice.\(sourceID)")
            .confirmationDialog(
                ServerIdentityNoticeText.title,
                isPresented: Binding(
                    get: { reviewing != nil },
                    set: { if !$0 { reviewing = nil } }
                ),
                titleVisibility: .visible,
                presenting: reviewing
            ) { notice in
                Button(ServerIdentityNoticeText.trust) {
                    ServerIdentityNoticeBoard.shared.trust(notice)
                }
                Button(ServerIdentityNoticeText.keepNotConnecting) {
                    ServerIdentityNoticeBoard.shared.keepNotConnecting(notice)
                }
                Button("cancel", role: .cancel) {}
            } message: { notice in
                Text(verbatim: ServerIdentityNoticeText.message(notice) + "\n\n" + ServerIdentityNoticeText.decisionMessage)
            }
        }
    }
}
