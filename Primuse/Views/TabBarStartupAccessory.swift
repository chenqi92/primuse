#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 冷启动首帧同步缓存上次播放会话文件是否存在，避免每次视图求值重复访问文件系统。
@MainActor
final class LaunchPersistedSessionCache {
    private var cachedURL: URL?
    private var cachedExists = false

    func hasPersistedSession(at url: URL) -> Bool {
        if cachedURL == url { return cachedExists }
        cachedURL = url
        cachedExists = TabBarStartupPolicy.hasPersistedSession(at: url)
        return cachedExists
    }
}

/// 系统底部附件和全宽条各自托管内容。只在迷你条内部切换读屏可见性，保留收起时的落点和触摸路径。
private struct MiniPlayerAccessibility: ViewModifier {
    @Binding var isCovered: Bool
    var isLive = true

    func body(content: Content) -> some View {
        content.accessibilityHidden(!isLive || isCovered)
    }
}

@available(iOS 26.0, *)
struct NowPlayingAccessory: View {
    var onTap: () -> Void
    var accessoryState: TabBarStartupPolicy.SystemBottomAccessoryState = .live
    /// 标签栏整条收起、底下只剩这一条。系统这时也报 `.inline`，但它占满整宽，仍按平时的样子摆。
    var standsAlone = false
    var isPlayerCovering: Binding<Bool> = .constant(false)
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    private var isInline: Bool { placement == .inline && !standsAlone }
    private var isLive: Bool { accessoryState == .live }

    var body: some View {
        Group {
            if isLive {
                HStack(spacing: 0) {
                    MiniPlayerSwipeContent(
                        onTap: onTap,
                        artworkSize: isInline ? 32 : 30,
                        artworkCornerRadius: 6,
                        artworkTrailingSpacing: isInline ? 10 : 8,
                        titleFont: isInline ? .caption : .subheadline
                    )

                    MiniPlayerTransportControls(
                        isInline: isInline,
                        showsNextButton: !isInline,
                        regularIconSize: 18
                    )
                }
                .id("live")
            } else {
                restoringPlaceholder
                    .id("placeholder")
            }
        }
        .padding(.horizontal, isInline ? 12 : 16)
        .padding(.vertical, isInline ? 2 : 4)
        .background(NowPlayingCapsuleProbe())
        .allowsHitTesting(accessoryState.isInteractive)
        .modifier(MiniPlayerAccessibility(isCovered: isPlayerCovering, isLive: isLive))
        .pmAnimation(.contentAppear, value: isLive)
    }

    /// 播放会话恢复中的等高占位，确保少于 4 个标签时冷启动首帧即稳定于最终标签栏宽度。
    private var restoringPlaceholder: some View {
        let artworkSize: CGFloat = isInline ? 32 : 30
        return HStack(spacing: isInline ? 10 : 8) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(0.18))
                .frame(width: artworkSize, height: artworkSize)
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary.opacity(0.6))
                }

            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.secondary.opacity(0.16))
                .frame(width: isInline ? 88 : 132, height: 12)

            Spacer(minLength: 0)

            Image(systemName: "play.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary.opacity(0.35))
                .frame(width: 36, height: 36)
        }
        .frame(minHeight: 44)
    }
}

/// iOS 26.1 以前标准标签栏上方的叠加式迷你播放条：
/// - iOS 26.0：系统 `tabViewBottomAccessory` 尚无 `isEnabled:` 重载，外层自绘与 26.1+ 同款的液态玻璃胶囊；
/// - iOS 18（及 `PRIMUSE_DEBUG_LEGACY_CHROME=1` 强制旧版调试）：贴合传统直角标签栏顶边的全宽磨砂条，
///   展开、收起时和播放页是同一块（见 `LegacyMiniPlayerStrip`）。
struct LegacyNowPlayingAccessory: View {
    var onTap: () -> Void
    var forcesLegacyStrip = LegacyBottomChromeDebug.isForced
    /// 标签栏整条收起、底下只剩这一条：磨砂要自己铺到屏幕底边。
    var standsAlone = false
    var isPlayerCovering: Binding<Bool> = .constant(false)
    @Environment(\.pmHeightClass) private var heightClass
    @ScaledMetric(relativeTo: .subheadline) private var contentHeight: CGFloat = 44

    var body: some View {
        if forcesLegacyStrip {
            legacyStrip
        } else if #available(iOS 26.0, *) {
            floatingGlassCapsule
        } else {
            legacyStrip
        }
    }

    @available(iOS 26.0, *)
    private var floatingGlassCapsule: some View {
        HStack(spacing: 0) {
            MiniPlayerSwipeContent(
                onTap: onTap,
                artworkSize: 30,
                artworkCornerRadius: 6,
                artworkTrailingSpacing: 8,
                titleFont: .subheadline,
                contentHeight: contentHeight
            )

            MiniPlayerTransportControls(
                showsNextButton: true,
                regularIconSize: 18
            )
            .tint(.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, heightClass.value(4, compact: 2))
        .frame(maxWidth: heightClass.value(620, compact: 420))
        .glassEffect(.regular.interactive(), in: Capsule())
        .contentShape(Capsule())
        .modifier(MiniPlayerAccessibility(isCovered: isPlayerCovering))
        .background(NowPlayingCapsuleProbe())
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, heightClass.value(6, compact: 4))
        .padding(.bottom, heightClass.value(8, compact: 6))
    }

    private var legacyStrip: some View {
        LegacyMiniPlayerStrip(content: MiniPlayerView(onTap: onTap)
            .modifier(MiniPlayerAccessibility(isCovered: isPlayerCovering)))
            .frame(maxWidth: .infinity)
            .frame(height: contentHeight + heightClass.value(12, compact: 6))
            // 探针留在静止位置，条被播放页带着走的时候再次点开，仍从同一个底栏起步。
            .background(NowPlayingCapsuleProbe())
            .overlay(alignment: .bottom) {
                if standsAlone {
                    Color.clear.frame(height: 0).background(.ultraThinMaterial, ignoresSafeAreaEdges: .bottom)
                }
            }
    }
}

extension View {
    /// iOS 26.1 之前的迷你条叠在标签栏上方、不进安全区（见 `BottomChromeClearancePolicy`）。
    /// 挂在标签页内容上，整个标签页（推进去的详情页、设置里的表单）都滚到迷你条上面为止，
    /// 不必每个页面各留一段底部空白。
    func legacyMiniPlayerClearance(
        _ height: CGFloat,
        onTabBarClearanceChange: @escaping (CGFloat) -> Void
    ) -> some View {
        modifier(LegacyMiniPlayerClearance(height: height, onTabBarClearanceChange: onTabBarClearanceChange))
    }

    /// 给所在的导航栈（根页和推进去的每一页）在底部让出 `height`。iPad 侧栏布局的详情栏用它
    /// 给浮在外层的迷你条让位。
    func navigationStackBottomReserve(_ height: CGFloat) -> some View {
        background(BottomSafeAreaReserve(height: height, container: .navigationStack))
    }
}

private struct LegacyMiniPlayerClearance: ViewModifier {
    let height: CGFloat
    let onTabBarClearanceChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if LegacyBottomChromeDebug.isForced {
            content.background(BottomSafeAreaReserve(
                height: height, container: .tabChild, onTabBarClearanceChange: onTabBarClearanceChange
            ))
        } else if #available(iOS 26.1, *) {
            content
        } else {
            content.background(BottomSafeAreaReserve(
                height: height, container: .tabChild, onTabBarClearanceChange: onTabBarClearanceChange
            ))
        }
    }
}

/// 给所在的容器控制器加一段 `additionalSafeAreaInsets.bottom`，并在叠加迷你条模式下上报系统 `UITabBar` 的真实顶边高度。
struct BottomSafeAreaReserve: UIViewControllerRepresentable {
    enum Container {
        /// 挂在 UITabBarController 下的那个标签子控制器。
        case tabChild
        /// 最近的导航控制器（iPad 分栏的详情栏）。
        case navigationStack
    }

    let height: CGFloat
    let container: Container
    var onTabBarClearanceChange: ((CGFloat) -> Void)? = nil

    func makeUIViewController(context: Context) -> ReserveController {
        ReserveController(container: container)
    }

    func updateUIViewController(_ controller: ReserveController, context: Context) {
        controller.height = height
        controller.onTabBarClearanceChange = onTabBarClearanceChange
        controller.apply()
    }

    static func dismantleUIViewController(_ controller: ReserveController, coordinator: ()) {
        controller.height = 0
        controller.apply()
    }

    final class ReserveController: UIViewController {
        let container: Container
        var height: CGFloat = 0
        var onTabBarClearanceChange: ((CGFloat) -> Void)?
        /// 已经加到容器上的那一份。只增减自己这份，不动别处设的值。
        private var applied: CGFloat = 0
        private var lastReportedClearance: CGFloat?
        private weak var target: UIViewController?

        init(container: Container) {
            self.container = container
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            let view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            self.view = view
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            reportTabBarClearanceIfNeeded()
        }

        func apply() {
            let current = Self.container(of: self, kind: container)
            if let previous = target, previous !== current {
                previous.additionalSafeAreaInsets.bottom -= applied
                applied = 0
            }
            target = current
            reportTabBarClearanceIfNeeded()
            guard let current else {
                applied = 0
                return
            }
            let delta = height - applied
            guard delta != 0 else { return }
            current.additionalSafeAreaInsets.bottom += delta
            applied = height
        }

        private func reportTabBarClearanceIfNeeded() {
            guard container == .tabChild,
                  let onTabBarClearanceChange,
                  let tabChild = target,
                  let tabBarController = tabChild.parent as? UITabBarController,
                  tabBarController.selectedViewController === tabChild,
                  let tabRoot = tabBarController.viewIfLoaded,
                  let window = view.window else { return }
            let tabBar = tabBarController.tabBar
            guard !tabBar.isHidden, tabBar.alpha > 0.01, tabBar.bounds.height > 0 else { return }
            // 播放页拉起时标签页父层在缩放，窗口坐标会把这段临时位移算进底栏的永久留白。
            let tabBarFrame = tabBar.convert(tabBar.bounds, to: tabRoot)
            let clearance: CGFloat
            if tabBarFrame.maxY <= tabRoot.bounds.midY {
                clearance = 0
            } else {
                clearance = max(0, tabRoot.bounds.maxY - window.safeAreaInsets.bottom - tabBarFrame.minY)
            }
            if let last = lastReportedClearance, abs(last - clearance) <= 0.5 { return }
            lastReportedClearance = clearance
            Task { @MainActor in onTabBarClearanceChange(clearance) }
        }

        private static func container(of controller: UIViewController, kind: Container) -> UIViewController? {
            var current = controller
            while let parent = current.parent {
                switch kind {
                case .tabChild:
                    if parent is UITabBarController { return current }
                case .navigationStack:
                    if parent is UINavigationController { return parent }
                }
                current = parent
            }
            return nil
        }
    }
}
#endif
