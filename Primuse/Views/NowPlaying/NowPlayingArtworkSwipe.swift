import PrimuseKit
import SwiftUI

/// 播放页封面左右滑切歌。和转轮用同一块起手区域(封面与歌名那一块,不含左边沿的侧滑收起)、
/// 同样的生效条件(竖屏、音乐、不在歌词里):转轮开着时这一下归转面,关着时归切歌,同一个地方同一个手势只做一件事。
/// 门槛和沉浸式播放页的横划切歌一样(`TrackSwipeMetrics.playerArtwork`),能不能滑在一下拖动第一次移动时问一次。
///
/// 大封面画在飞行封面那一层、按锚点摆,挪封面槽位会让锚点每帧重算;跟手的是整面播放器的一小段位移,
/// 只有 `NowPlayingArtworkSwipeOffset` 和方向提示读它,播放页本身不因拖动重算。
struct NowPlayingArtworkSwipe: ViewModifier {
    /// 转轮没开。开着时横滑归转轮(`NowPlayingCarouselContainer`),这里整个不接手势。
    let isEnabled: Bool
    let containerWidth: CGFloat
    /// 起手点在不在封面与歌名那一块(和转轮停在播放器上时的 `playerSwipeRegion` 是同一个)。
    let region: (CGPoint) -> Bool
    /// 此刻的版式与播放内容能不能滑(和转轮的生效条件一致,另加歌词没盖住封面)。
    let allowsSwipe: () -> Bool

    #if os(iOS)
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var feedback = MiniPlayerSwipeFeedback(metrics: .playerArtwork)
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .modifier(NowPlayingArtworkSwipeOffset(feedback: feedback))
            .overlay { NowPlayingArtworkSwipeHint(feedback: feedback) }
            // 被系统接走(通知中心、控制中心)时没有结束回调:位移与提示照松手收回。
            .pmGesture(swipeGesture, attachment: .simultaneous, including: isEnabled ? .all : .subviews) {
                feedback.settle(reduceMotion: reduceMotion)
            }
        #else
        content
        #endif
    }

    #if os(iOS)
    private var swipeGesture: some Gesture {
        let feedback = feedback
        let width = containerWidth
        return DragGesture(minimumDistance: TrackSwipeMetrics.playerArtwork.minimumGestureDistance, coordinateSpace: .global)
            .onChanged { value in
                feedback.track(sample(value, width: width), reduceMotion: reduceMotion) {
                    region(value.startLocation) && allowsSwipe()
                }
            }
            .onEnded { value in
                let action = feedback.finish(sample(value, width: width), reduceMotion: reduceMotion) {
                    region(value.startLocation) && allowsSwipe()
                }
                if let action { perform(action) }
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

#if os(iOS)
/// 整面播放器跟着手指挪一小段(减弱动态效果时不挪,只出方向提示)。
private struct NowPlayingArtworkSwipeOffset: ViewModifier {
    let feedback: MiniPlayerSwipeFeedback

    func body(content: Content) -> some View {
        content.offset(x: feedback.offset)
    }
}

/// 往哪边切:手指那一侧露出上一首 / 下一首的记号,大致齐着封面的高度。
private struct NowPlayingArtworkSwipeHint: View {
    let feedback: MiniPlayerSwipeFeedback

    var body: some View {
        if let hint = feedback.hint {
            GeometryReader { proxy in
                Image(systemName: hint == .next ? "forward.fill" : "backward.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .position(x: hint == .next ? proxy.size.width - 30 : 30, y: proxy.size.height * 0.3)
            }
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
#endif
