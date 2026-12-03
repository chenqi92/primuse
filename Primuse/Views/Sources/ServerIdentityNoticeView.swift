import PrimuseKit
import SwiftUI

/// 提示里的文字，手机、Mac、电视共用。
enum ServerIdentityNoticeText {
    static var title: String { PMString("server_identity_notice_title") }

    static func message(_ notice: ServerIdentityNotice) -> String {
        PMString("server_identity_notice_message", notice.address)
    }

    static var choose: String { PMString("server_identity_notice_choose") }
    static var trust: String { PMString("server_identity_trust_action") }
    static var keepNotConnecting: String { PMString("server_identity_keep_not_connecting_action") }
    static var decisionMessage: String { PMString("server_identity_decision_message") }
}

// Apple TV 只共用上面的文案，卡片按电视的焦点交互另写（`TVServerIdentityNoticeCard`）。
#if !os(tvOS)
/// 源卡片与源详情页上的「这个地址上的不是之前那台服务器」。点一下给两个选择：
/// 信任这台服务器，或者保持不连接。没有要处理的就不占位置。
struct ServerIdentityNoticeView: View {
    let sourceID: String

    @State private var reviewing: ServerIdentityNotice?

    var body: some View {
        if let notice = ServerIdentityNoticeBoard.shared.notices(for: sourceID).first {
            Button {
                reviewing = notice
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.shield")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: ServerIdentityNoticeText.title)
                            .fontWeight(.semibold)
                        Text(verbatim: ServerIdentityNoticeText.message(notice))
                            .foregroundStyle(.secondary)
                        Text(verbatim: ServerIdentityNoticeText.choose)
                            .fontWeight(.semibold)
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 2)
                    }
                    .font(.caption)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    Color.orange.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sources.serverIdentityNotice.\(sourceID)")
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
#endif
