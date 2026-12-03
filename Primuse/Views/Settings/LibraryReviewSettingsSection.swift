import PrimuseKit
import SwiftUI

/// 「资料库」设置页最上面那一组:自己的评分与评论,下面一行是评论 API 服务(看别人对这首歌的评论)。
/// 评论服务原来挂在「服务与集成」里,和自己的评论分在两处找;现在挨着放,播放页的评论页里两样也放在一起。
struct LibraryReviewSettingsSection: View {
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

            NavigationLink(value: SettingsDestination.page(.comments, nil)) {
                LabeledContent {
                    Text(verbatim: CommentAPIServerStore.enabledSummary(count: serverStore.enabledServers.count))
                } label: {
                    Label(LocalizedStringKey(SettingsPage.comments.titleKey), systemImage: SettingsPage.comments.icon)
                }
            }
            .settingsAnchor("comments.servers")
        }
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
