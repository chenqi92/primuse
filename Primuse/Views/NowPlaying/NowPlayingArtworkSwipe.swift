import PrimuseKit
import SwiftUI

/// 播放页封面左右滑切歌。与转轮共享竖屏音乐播放页的封面区域，转轮翻页优先。
/// 门槛和沉浸式播放页的横划切歌一样(`TrackSwipeMetrics.playerArtwork`),能不能滑在一下拖动第一次移动时问一次。
///
/// 拖动时画面不动、也不出方向记号:整面播放器跟手挪开会在两边露出底色,看着割裂。滑过门槛松手就切,
/// 和点上一首 / 下一首一样;没过门槛松手什么也不发生。
struct NowPlayingArtworkSwipe: ViewModifier {
    let isEnabled: Bool
    let containerWidth: CGFloat
    /// 起手点在不在封面与歌名那一块(和转轮停在播放器上时的 `playerSwipeRegion` 是同一个)。
    let region: (CGPoint) -> Bool
    /// 此刻的版式与播放内容能不能滑(和转轮的生效条件一致,另加歌词没盖住封面)。
    let allowsSwipe: () -> Bool

    #if os(iOS)
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var drag = Drag()

    private final class Drag {
        var isAllowed: Bool?
    }
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            // 被系统接走(通知中心、控制中心)时没有结束回调:照松手清掉这一下的记录。
            .pmGesture(swipeGesture, attachment: .simultaneous, including: isEnabled ? .all : .subviews) {
                drag.isAllowed = nil
            }
        #else
        content
        #endif
    }

    #if os(iOS)
    /// 起手只记录资格。速度、方向和距离留给松手一次判定，不逐帧计算迷你条的提示和位移。
    private var swipeGesture: some Gesture {
        let drag = drag
        let width = containerWidth
        return DragGesture(minimumDistance: TrackSwipeMetrics.playerArtwork.minimumGestureDistance, coordinateSpace: .global)
            .onChanged { value in
                guard drag.isAllowed == nil else { return }
                drag.isAllowed = region(value.startLocation) && allowsSwipe()
            }
            .onEnded { value in
                defer { drag.isAllowed = nil }
                guard drag.isAllowed ?? (region(value.startLocation) && allowsSwipe()),
                      let action = MiniPlayerSwipePolicy.action(for: sample(value, width: width), metrics: .playerArtwork)
                else { return }
                perform(action)
            }
    }

    private func sample(_ value: DragGesture.Value, width: CGFloat) -> MiniPlayerSwipeSample {
        MiniPlayerSwipeSample(
            translationX: value.translation.width,
            translationY: value.translation.height,
            velocityX: value.velocity.width,
            velocityY: value.velocity.height,
            startX: value.startLocation.x,
            containerWidth: width,
            isRightToLeft: layoutDirection == .rightToLeft
        )
    }

    /// 横划切歌和点上一首 / 下一首是同一件事,手上也是同一下(和沉浸式播放页一致)。
    private func perform(_ action: MiniPlayerSwipeAction) {
        PMHaptics.transportTapped()
        Task { @MainActor in
            switch action {
            case .previous: await player.previous()
            case .next: await player.next()
            }
        }
    }
    #endif
}
