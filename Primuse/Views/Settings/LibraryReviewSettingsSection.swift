import PrimuseKit
import SwiftUI

/// 「资料库」设置页最上面那一组:自己的评分与评论,下面一行是评论 API 服务(看别人对这首歌的评论)。
/// 评论服务原来挂在「服务与集成」里,和自己的评论分在两处找;现在挨着放,播放页的评论页里两样也放在一起。
///
/// 资料库页整页处于编辑态(给分区排序用),编辑态下列表里的 `NavigationLink` 行会被系统禁用、点了不跳,
/// 所以评论服务这一行用按钮打开,由页面挂 `commentServersDestination(isPresented:)` 推进服务列表。
struct LibraryReviewSettingsSection: View {
    @Binding var showsCommentServers: Bool
    @AppStorage(LibraryReviewPreferences.enabledKey)
    private var ratingsAndCommentsEnabled = false
    @State private var serverStore = CommentAPIServerStore.shared

    var body: some View {
        Section {
            Toggle(isOn: $ratingsAndCommentsEnabled) {
                SettingsInfoLabel("library_review_feature_title") {
                    Text("library_review_feature_description")
                }
            }
            .settingsAnchor("library.ratingsAndComments")

            Button {
                showsCommentServers = true
            } label: {
                HStack(spacing: 8) {
                    LabeledContent {
                        Text(verbatim: CommentAPIServerStore.enabledSummary(count: serverStore.enabledServers.count))
                            .foregroundStyle(Color.secondary)
                    } label: {
                        Label {
                            Text(LocalizedStringKey(SettingsPage.comments.titleKey))
                                .foregroundStyle(Color.primary)
                        } icon: {
                            Image(systemName: SettingsPage.comments.icon)
                        }
                    }
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .settingsAnchor("comments.servers")
        }
    }
}

extension View {
    /// 资料库设置页挂在 `Form` 外层:点「评论 API 服务」那一行时推进服务列表。
    func commentServersDestination(isPresented: Binding<Bool>) -> some View {
        navigationDestination(isPresented: isPresented) { CommentAPIServersView() }
    }
}

extension CommentAPIServerStore {
    /// 设置里那一行右边的状态:没有启用的服务时写「尚未配置地址」,否则写启用了几个。
    static func enabledSummary(count: Int) -> String {
        count == 0
            ? String(localized: "comments_server_none")
            : String(format: String(localized: "comments_server_count_format"), count)
    }
}
