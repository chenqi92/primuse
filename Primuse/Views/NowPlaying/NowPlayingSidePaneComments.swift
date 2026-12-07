import PrimuseKit
import SwiftUI

extension NowPlayingSidePaneTab {
    var title: String {
        switch self {
        case .lyrics: String(localized: "lyrics_title")
        case .queue: String(localized: "up_next")
        case .comments: String(localized: "comments_title")
        }
    }

    /// 右栏顶上那排页签。
    static func paneItems(offersComments: Bool) -> [PlayerPaneTabBar<Self>.Item] {
        tabs(offersComments: offersComments).map { .init(value: $0, title: $0.title) }
    }
}

/// iPhone Duo 内屏分栏时右栏的「评论」页:和转轮的评论面是同一份(我的评论、热评、全部评论),用播放页的配色。
/// 只在这一页选着时挂上,挂上就加载;评论列表在自己里面滚动,不牵动播放页重排。
struct NowPlayingSidePaneComments: View {
    let appearance: NowPlayingAppearance

    var body: some View {
        #if os(iOS)
        NowPlayingCarouselCommentsFace(
            context: NowPlayingCarouselFaceContext(phase: .settled, isSurfaceExposed: true, cards: []),
            appearance: appearance
        )
        // 和顶上页签的左边缘(24)对齐:评论面自己左右留了 14–16。
        .padding(.horizontal, 8)
        #else
        EmptyView()
        #endif
    }
}
