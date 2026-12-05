#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › 资料库那一组里、紧挨「评分与评论」的一行:评论 API 服务。原来在侧栏单独占一页,
/// 和自己的评论分在两处找;现在点右边写着启用了几个的按钮,弹出同一份服务列表。
struct MacCommentServicesSettingsRow: View {
    @State private var serverStore = CommentAPIServerStore.shared
    @State private var showsServers = false

    var body: some View {
        MacSTRow(SettingsPage.comments.title, hint: String(localized: "player_carousel_face_comments_summary")) {
            MacSTButton(
                title: CommentAPIServerStore.enabledSummary(count: serverStore.enabledServers.count),
                systemImage: SettingsPage.comments.icon
            ) {
                showsServers = true
            }
        }
        .settingsAnchor("comments.servers")
        .sheet(isPresented: $showsServers) {
            MacCommentServicesSheet()
        }
    }
}

/// 评论 API 服务的列表、添加与本机过滤记录,和原来那一页是同一个视图。
private struct MacCommentServicesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text(verbatim: SettingsPage.comments.title),
                systemImage: SettingsPage.comments.icon,
                onClose: { dismiss() }
            )
            ScrollView(.vertical) {
                CommentAPIServersView()
                    .padding(MacSheetMetrics.horizontalPadding)
            }
            MacSheetFooter {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 600, height: 580)
        .background(PMColor.bg)
    }
}
#endif
