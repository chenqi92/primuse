#if os(iOS)
import PrimuseKit
import SwiftUI

/// 播放页收起落定后，让弹簧收尾、迷你条与底栏先以满帧稳定，再唤醒首页观察者与后台推荐任务。
enum PlayerCoveredSettlePolicy {
    static let uncoverReleaseDelay: Duration = .milliseconds(320)
}

/// 独立记录播放页开合交互与全屏遮挡期间的推荐推算暂停，不再包裹下层 `TabView` 容器。
struct PlayerCoveredWorkTracker: View {
    @Binding var isPlayerPresented: Bool
    @Binding var isPlayerCovering: Bool
    @State private var presentationWorkOwner = UUID()
    @State private var unsuspendTask: Task<Void, Never>?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: isPlayerPresented) { oldValue, presented in
                if oldValue != presented {
                    UserScrollActivityMonitor.shared.recordInteraction(
                        lasting: PlayerCoveredContentLayout.presentationTransitionDuration
                    )
                }
            }
            .onChange(of: isPlayerCovering, initial: true) { oldValue, covered in
                unsuspendTask?.cancel()
                unsuspendTask = nil
                if covered || oldValue == covered {
                    ListeningIntentService.shared.setRefreshSuspended(covered, for: .player(presentationWorkOwner))
                    AlbumRecommendationService.shared.setRefreshSuspended(covered, for: .player(presentationWorkOwner))
                } else {
                    let owner = presentationWorkOwner
                    unsuspendTask = Task { @MainActor in
                        do {
                            try await Task.sleep(for: PlayerCoveredSettlePolicy.uncoverReleaseDelay)
                        } catch {
                            return
                        }
                        guard !isPlayerCovering else { return }
                        ListeningIntentService.shared.setRefreshSuspended(false, for: .player(owner))
                        AlbumRecommendationService.shared.setRefreshSuspended(false, for: .player(owner))
                    }
                }
            }
            .onDisappear {
                unsuspendTask?.cancel()
                unsuspendTask = nil
                ListeningIntentService.shared.setRefreshSuspended(false, for: .player(presentationWorkOwner))
                AlbumRecommendationService.shared.setRefreshSuspended(false, for: .player(presentationWorkOwner))
            }
    }
}

/// 仅向首页子树注入 `playerCoversContent`，避免展开/收起时更新资料库等其余标签的导航宿主环境。
/// 收起落定那一帧延后释放遮挡标记，避免弹簧落地与首页环境重算同帧碰撞。
struct PlayerCoveredHomeScope<Content: View>: View {
    @Binding var isCovered: Bool
    @ViewBuilder let content: () -> Content
    @State private var effectiveCovered = false
    @State private var uncoverTask: Task<Void, Never>?

    var body: some View {
        content()
            .environment(\.playerCoversContent, effectiveCovered)
            .onChange(of: isCovered, initial: true) { _, covered in
                uncoverTask?.cancel()
                uncoverTask = nil
                if covered {
                    if !effectiveCovered { effectiveCovered = true }
                } else if effectiveCovered {
                    uncoverTask = Task { @MainActor in
                        do {
                            try await Task.sleep(for: PlayerCoveredSettlePolicy.uncoverReleaseDelay)
                        } catch {
                            return
                        }
                        if !isCovered { effectiveCovered = false }
                    }
                }
            }
            .onDisappear {
                uncoverTask?.cancel()
                uncoverTask = nil
            }
    }
}

/// 播放页内部实际消费的动态环境签名。外层 `GeometryReader` 或 `PlayerOverlay` 仅因相位、胶囊外框刷新时，
/// 只要内容与这些环境值均未变化，就不必把整包 `EnvironmentValues` 重新灌入 `UIHostingController`。
struct PlayerHostEnvironmentSignature: Equatable {
    let colorScheme: ColorScheme
    let appColorScheme: ColorScheme?
    let playerForcesDarkAppearance: Bool
    let playerSurfaceIsAwake: Bool
    let lyricsTypeface: LyricsTypeface
    let duoMusicStyle: DuoMusicStyle
    let scenePhase: ScenePhase
    let layoutDirection: LayoutDirection
    let dynamicTypeSize: DynamicTypeSize
    let horizontalSizeClass: UserInterfaceSizeClass?
    let verticalSizeClass: UserInterfaceSizeClass?
    let displayScale: CGFloat
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let voiceOverEnabled: Bool
    let switchControlEnabled: Bool
    let colorSchemeContrast: ColorSchemeContrast
    let isEnabled: Bool
    let heightClass: PMHeightClass
    let verticalBarEdge: HorizontalEdge?
    let isPhoneIdiom: Bool
    #if DEBUG
    let debugFoldAxis: Axis?
    let debugPlayerMode: String?
    let debugSuppressesVerticalBar: Bool
    #endif
    let queueParksAtCurrent: Bool

    init(_ env: EnvironmentValues) {
        colorScheme = env.colorScheme
        appColorScheme = env.appColorScheme
        playerForcesDarkAppearance = env.playerForcesDarkAppearance
        playerSurfaceIsAwake = env.playerSurfaceIsAwake
        lyricsTypeface = env.lyricsTypeface
        duoMusicStyle = env.duoMusicStyle
        scenePhase = env.scenePhase
        layoutDirection = env.layoutDirection
        dynamicTypeSize = env.dynamicTypeSize
        horizontalSizeClass = env.horizontalSizeClass
        verticalSizeClass = env.verticalSizeClass
        displayScale = env.displayScale
        reduceMotion = env.accessibilityReduceMotion
        reduceTransparency = env.accessibilityReduceTransparency
        voiceOverEnabled = env.accessibilityVoiceOverEnabled
        switchControlEnabled = env.accessibilitySwitchControlEnabled
        colorSchemeContrast = env.colorSchemeContrast
        isEnabled = env.isEnabled
        heightClass = env.pmHeightClass
        verticalBarEdge = env.pmVerticalBarEdge
        isPhoneIdiom = env.pmIsPhoneIdiom
        #if DEBUG
        debugFoldAxis = env.pmDebugFoldAxis
        debugPlayerMode = env.pmDebugPlayerMode
        debugSuppressesVerticalBar = env.pmDebugSuppressesVerticalBar
        #endif
        queueParksAtCurrent = env.queueParksAtCurrent
    }
}
#endif
