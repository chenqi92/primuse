#if os(tvOS)
import SwiftUI

/// Centralized visibility and lifecycle gate for continuous tvOS animations
/// (30 Hz timelines, repeat-forever floats, auto-scrolling excerpts, and
/// periodic refresh loops) so backgrounded or covered surfaces stay idle.
enum TVAnimationActivityPolicy {
    static func shouldAnimate(
        isEnabled: Bool = true,
        reduceMotion: Bool,
        scenePhase: ScenePhase,
        isOccluded: Bool
    ) -> Bool {
        isEnabled && !reduceMotion && scenePhase == .active && !isOccluded
    }

    static func remainingInterval(
        interval: TimeInterval,
        elapsed: TimeInterval
    ) -> TimeInterval {
        max(0, interval - max(0, elapsed))
    }

    static func modalActivityOnDisappear(activePresentationCount: Int) -> Bool? {
        activePresentationCount > 0 ? false : nil
    }

    static func isHomeRecommendationClockActive(
        scenePhase: ScenePhase,
        canRotate: Bool,
        isPlayerPresented: Bool,
        activeHomePageID: String?,
        recommendationsPageID: String,
        hasBlockingModal: Bool
    ) -> Bool {
        guard scenePhase == .active, !isPlayerPresented, !hasBlockingModal else { return false }
        if let activeHomePageID {
            return activeHomePageID == recommendationsPageID
        }
        return canRotate
    }
}

/// 专辑页大封面的缓慢浮动:六七秒一个来回地上浮几点、略微放大,投影跟着变远变淡,像离开了
/// 页面;左右再按另一个节奏挪一点,两个节奏错开就不显得机械。只动封面这一层(动画限定在
/// 修饰器里,页面推入的位移不会被带着循环),「减弱动态效果」打开时静止。
struct TVArtworkGentleFloat: ViewModifier {
    var isPaused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lifted = false
    @State private var drifted = false

    private var isActive: Bool {
        TVAnimationActivityPolicy.shouldAnimate(
            reduceMotion: reduceMotion,
            scenePhase: scenePhase,
            isOccluded: isPaused || TVPlayerPresentationCenter.shared.isPresented
        )
    }

    func body(content: Content) -> some View {
        content
            .animation(isActive ? .easeInOut(duration: 6.5).repeatForever(autoreverses: true) : nil) {
                $0
                    .shadow(
                        color: TVColor.focusShadow.opacity(lifted ? 0.75 : 0.55),
                        radius: lifted ? 34 : 20,
                        x: 0,
                        y: lifted ? 26 : 12
                    )
                    .scaleEffect(lifted ? 1.02 : 1)
                    .offset(y: lifted ? -7 : 0)
            }
            .animation(isActive ? .easeInOut(duration: 9.5).repeatForever(autoreverses: true) : nil) {
                $0.offset(x: drifted ? 4 : 0)
            }
            .task(id: isActive) {
                guard isActive else {
                    lifted = false
                    drifted = false
                    return
                }
                // 等页面推入的动画走完再开始,封面先稳稳落位。
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                lifted = true
                drifted = true
            }
    }
}

/// 「正在播放」那一行的跳动音柱:播放时四根柱子按各自的节奏起落(两条不同频率的正弦叠在一起,
/// 不像单一往复那么机械),暂停时落成高低错落的一排静止。「减弱动态效果」打开时也静止。
struct TVNowPlayingBars: View {
    var isPlaying: Bool
    var color: Color = TVColor.brand
    var barWidth: CGFloat = 5
    var height: CGFloat = 24
    var pausesWhenPlayerPresented = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let restingLevels: [Double] = [0.45, 0.8, 0.6, 0.35]
    private static let speeds: [Double] = [2.3, 3.4, 2.8, 3.9]
    private static let phases: [Double] = [0, 1.3, 2.5, 0.7]

    var body: some View {
        let animates = TVAnimationActivityPolicy.shouldAnimate(
            isEnabled: isPlaying,
            reduceMotion: reduceMotion,
            scenePhase: scenePhase,
            isOccluded: pausesWhenPlayerPresented && TVPlayerPresentationCenter.shared.isPresented
        )
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animates)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: barWidth * 0.7) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule()
                        .fill(color)
                        .frame(width: barWidth, height: height * Self.level(index, time: time, animates: animates))
                }
            }
            .frame(height: height, alignment: .bottom)
        }
        .animation(.easeOut(duration: 0.25), value: animates)
        .accessibilityHidden(true)
    }

    private static func level(_ index: Int, time: TimeInterval, animates: Bool) -> CGFloat {
        guard animates else { return restingLevels[index] }
        let primary = sin(time * speeds[index] * .pi + phases[index])
        let secondary = sin(time * speeds[index] * 1.9 + phases[index] * 2)
        return CGFloat(min(1, max(0.18, 0.56 + 0.3 * primary + 0.14 * secondary)))
    }
}
#endif
