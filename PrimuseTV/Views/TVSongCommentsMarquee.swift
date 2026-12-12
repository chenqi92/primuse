#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 评论页的滚动模式：评论卡片按顺序交替分到上下两排，下排错开半张卡，整体从右往左匀速接力滚过
/// （`TVTickerRelay`）。卡片是普通视图、不可聚焦，左栏的按钮照常能按；正文比列表小一档，
/// 卡片在几档宽度里挑第一档放得下全文的，最宽一档仍放不下才在末行省略。
/// 只循环已经加载的评论，不自动翻页。开着「减弱动态效果」或旁白时评论页改回列表（由外面判断）。
struct TVSongCommentsMarquee: View {
    let items: [SongCommentItem]
    var isRunning = true

    private static let laneSpacing: CGFloat = 24
    @State private var containerHeight: CGFloat = 0

    /// 两排一样高，各占一半；只有一条评论时只排上面那一排，竖直居中。
    private var laneHeight: CGFloat {
        max(0, (containerHeight - Self.laneSpacing) / 2)
    }

    private var uniqueItems: [SongCommentItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        let cards = uniqueItems
        let lanes = SongCommentTickerPolicy.lanes(count: cards.count)
        VStack(spacing: Self.laneSpacing) {
            lane(lanes.top.map { cards[$0] }, leadIn: 0)
            if !lanes.bottom.isEmpty {
                lane(lanes.bottom.map { cards[$0] }, leadIn: SongCommentTickerPolicy.cardLaneStagger)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { containerHeight = $0 }
        // 换了排序、换了评论源、刷新过:两排从头接力。
        .id(cards.map(\.id))
    }

    private func lane(_ cards: [SongCommentItem], leadIn: Double) -> some View {
        Group {
            if laneHeight > 0 {
                TVTickerRelay(
                    items: cards.map(TVCommentCardPiece.init),
                    speed: SongCommentTickerPolicy.cardSpeed,
                    isRunning: isRunning,
                    leadInDistance: leadIn
                ) { piece in
                    TVCommentMarqueeCard(item: piece.item, height: laneHeight)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: laneHeight)
    }
}

/// 走字带上的一张评论卡。
private struct TVCommentCardPiece: TVTickerItem {
    let item: SongCommentItem
    var id: String { item.id }
    var spacingBefore: Double { SongCommentTickerPolicy.cardSpacing }
}

/// 滚动模式的评论卡：高度跟这一排一样，宽度挑第一档放得下全文的。
private struct TVCommentMarqueeCard: View {
    let item: SongCommentItem
    let height: CGFloat

    var body: some View {
        // 按内容的理想高度挑：前几档要整段排得下，最后一档兜底。挑好以后统一撑满这一排的高度。
        ViewThatFits(in: .vertical) {
            content(width: 480, wholeText: true)
            content(width: 640, wholeText: true)
            content(width: 800, wholeText: true)
            content(width: 960, wholeText: false)
        }
        .frame(height: height, alignment: .top)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func content(width: CGFloat, wholeText: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Text(verbatim: item.content)
                .tvFont(size: 24, weight: .regular, relativeTo: .body)
                .foregroundStyle(TVColor.text.opacity(0.94))
                .lineSpacing(6)
                .multilineTextAlignment(.leading)
                // 最宽一档按卡片高度能排几行排几行，末行省略。
                .fixedSize(horizontal: false, vertical: wholeText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .frame(width: width, alignment: .topLeading)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            TVCommentAvatar(urlString: item.avatarURL, authorName: item.authorName, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: item.authorName)
                        .tvFont(size: 24, weight: .semibold, relativeTo: .headline)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)
                    TVCommentBadge(item: item)
                }
                let meta = TVSongCommentsView.metaLine(for: item)
                if !meta.isEmpty {
                    Text(verbatim: meta)
                        .tvFont(.meta)
                        .foregroundStyle(TVColor.textFaint)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let likes = item.likedCount, likes > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "hand.thumbsup")
                        .font(.system(size: 18, weight: .medium))
                    Text(verbatim: CommentAPIServerPolicy.compactLikeCount(likes))
                        .tvFont(.meta)
                        .monospacedDigit()
                }
                .foregroundStyle(TVColor.textMuted)
            }
        }
    }
}

/// 评论作者名旁的小标签：置顶，或服务端给的徽标。列表和滚动模式共用。
struct TVCommentBadge: View {
    let item: SongCommentItem

    var body: some View {
        if item.isPinned {
            label(String(localized: "comments_badge_pinned"), color: TVColor.brand)
        } else if let badge = item.badge, !badge.isEmpty {
            label(badge, color: Color.orange)
        }
    }

    private func label(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .tvFont(size: 18, weight: .semibold, relativeTo: .caption2)
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
    }
}
#endif
