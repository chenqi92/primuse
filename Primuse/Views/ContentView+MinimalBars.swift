#if os(iOS)
import Observation
import PrimuseKit
import SwiftUI

enum MinimalLandingPageDecision: Equatable, Sendable {
    case preserveCurrent
    case selectStored(LibrarySection)
    case selectLandingFallback
}

enum MinimalLandingPagePolicy {
    static func resolve(
        selectedTab: Int,
        hasPendingLibraryDeepLink: Bool,
        topTabs: [MinimalTopTab],
        minimalLibrarySection: LibrarySection?,
        mountedLibrarySection: LibrarySection?,
        storedSection: LibrarySection?,
        isSectionAvailable: (LibrarySection) -> Bool
    ) -> MinimalLandingPageDecision {
        if hasPendingLibraryDeepLink {
            return .preserveCurrent
        }
        let tab = AppTabSelectionPolicy.resolve(selectedTab)
        if tab == 0, topTabs.contains(.home) {
            return .preserveCurrent
        }
        if tab == 1,
           let section = minimalLibrarySection,
           isSectionAvailable(section),
           mountedLibrarySection == nil || mountedLibrarySection == section {
            return .preserveCurrent
        }
        if tab == 2 || tab == 3 {
            return .preserveCurrent
        }
        if tab == 1,
           let stored = storedSection,
           isSectionAvailable(stored),
           topTabs.contains(MinimalTopTab.tab(for: stored)) {
            return .selectStored(stored)
        }
        return .selectLandingFallback
    }
}

struct MinimalNavigationTopSnapshot: Equatable {
    let page: MinimalNavigationPage
    let topTabs: [MinimalTopTab]
    let musicSections: [LibrarySection]
    let isTopHidden: Bool
    let isBatchSelectionActive: Bool
    let searchContext: LibrarySearchScope?
}

/// 极简模式顶栏与停靠条的可观察状态。两项分开存，读者只订阅自己要画的那一边，
/// 避免外壳每次重算都通过环境击穿 `HomeTabPage.equatable()` 与 `LibraryTabPage.equatable()`。
@MainActor
@Observable
final class MinimalNavigationChromeState {
    var topSnapshot: MinimalNavigationTopSnapshot
    var isBottomVisible: Bool

    init(topSnapshot: MinimalNavigationTopSnapshot, isBottomVisible: Bool) {
        self.topSnapshot = topSnapshot
        self.isBottomVisible = isBottomVisible
    }
}

/// 极简模式顶栏与停靠条的最新回调和绑定持有者，身份不变、不可观察，更新时不触发视图失效。
@MainActor
final class MinimalNavigationChromeActions {
    var searchText: Binding<String> = .constant("")
    var searchScope: Binding<LibrarySearchScope?> = .constant(nil)
    var searchFieldActivationRequested: Binding<Bool> = .constant(false)
    var searchLayoutEditorRequested: Binding<Bool> = .constant(false)
    var onSelectTab: (MinimalTopTab) -> Void = { _ in }
    var onSelectSection: (LibrarySection) -> Void = { _ in }
    var onSearch: () -> Void = {}
    var onSettings: () -> Void = {}
    var onCancelSearch: () -> Void = {}
    var onPresentNowPlaying: () -> Void = {}
    var onShowQueue: () -> Void = {}

    init() {}
}

struct MinimalNavigationBars: Equatable {
    let state: MinimalNavigationChromeState
    let actions: MinimalNavigationChromeActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.actions === rhs.actions
    }
}

private struct MinimalNavigationBarsEnvironmentKey: EnvironmentKey {
    static var defaultValue: MinimalNavigationBars? { nil }
}

extension EnvironmentValues {
    var minimalNavigationBars: MinimalNavigationBars? {
        get { self[MinimalNavigationBarsEnvironmentKey.self] }
        set { self[MinimalNavigationBarsEnvironmentKey.self] = newValue }
    }
}

/// 在注入层持有身份稳定的 `MinimalNavigationChromeState` 与 `MinimalNavigationChromeActions`：
/// 外壳重算时只就地更新持有者，状态变化再经 `onChange` 同步给顶栏/停靠条叶视图，不再向环境塞 `AnyView`。
struct MinimalNavigationBarsScope: ViewModifier {
    let topSnapshot: MinimalNavigationTopSnapshot
    let isBottomVisible: Bool
    let configureActions: @MainActor (MinimalNavigationChromeActions) -> Void

    @State private var state: MinimalNavigationChromeState
    @State private var actions = MinimalNavigationChromeActions()

    init(
        topSnapshot: MinimalNavigationTopSnapshot,
        isBottomVisible: Bool,
        configureActions: @escaping @MainActor (MinimalNavigationChromeActions) -> Void
    ) {
        self.topSnapshot = topSnapshot
        self.isBottomVisible = isBottomVisible
        self.configureActions = configureActions
        _state = State(initialValue: MinimalNavigationChromeState(
            topSnapshot: topSnapshot,
            isBottomVisible: isBottomVisible
        ))
    }

    func body(content: Content) -> some View {
        let _ = configureActions(actions)
        content
            .environment(\.minimalNavigationBars, MinimalNavigationBars(state: state, actions: actions))
            .onChange(of: topSnapshot, initial: true) { _, next in
                if state.topSnapshot != next {
                    state.topSnapshot = next
                }
            }
            .onChange(of: isBottomVisible, initial: true) { _, next in
                if state.isBottomVisible != next {
                    state.isBottomVisible = next
                }
            }
    }
}

struct MinimalNavigationTopChromeHost: View {
    let bars: MinimalNavigationBars
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let snapshot = bars.state.topSnapshot
        let actions = bars.actions
        MinimalNavigationChromeLayout(
            visibility: snapshot.isTopHidden ? 0 : 1
        ) {
            Group {
                if snapshot.page == .search {
                    MinimalSearchBar(
                        text: actions.searchText,
                        scope: actions.searchScope,
                        context: snapshot.searchContext,
                        activationRequested: actions.searchFieldActivationRequested,
                        onSubmit: { SearchHistoryStore.record(actions.searchText.wrappedValue) },
                        onEditLayout: { actions.searchLayoutEditorRequested.wrappedValue = true },
                        onCancel: actions.onCancelSearch
                    )
                } else {
                    MinimalTopTabBar(
                        tabs: snapshot.topTabs,
                        selectedTab: snapshot.page.topTab,
                        musicSections: snapshot.musicSections,
                        selectedSection: {
                            if case .librarySection(let section) = snapshot.page { return section }
                            return nil
                        }(),
                        onSelectTab: actions.onSelectTab,
                        onSelectSection: actions.onSelectSection,
                        onSearch: actions.onSearch,
                        onSettings: actions.onSettings
                    )
                }
            }
            .opacity(snapshot.isTopHidden ? 0 : (snapshot.isBatchSelectionActive ? 0.42 : 1))
            .scaleEffect(x: 1, y: snapshot.isTopHidden ? 0.985 : 1, anchor: .top)
        }
        .clipped()
        .allowsHitTesting(!snapshot.isTopHidden && !snapshot.isBatchSelectionActive)
        .accessibilityHidden(snapshot.isTopHidden || snapshot.isBatchSelectionActive)
        .animation(reduceMotion ? nil : .smooth(duration: 0.26, extraBounce: 0), value: snapshot.isTopHidden)
    }
}

struct MinimalNavigationBottomChromeHost: View {
    let bars: MinimalNavigationBars

    var body: some View {
        NavigationPlayerDock(
            isBottomVisible: bars.state.isBottomVisible,
            onPresentNowPlaying: bars.actions.onPresentNowPlaying,
            onShowQueue: bars.actions.onShowQueue
        )
    }
}

struct NavigationPlayerDock: View {
    let isBottomVisible: Bool
    let onPresentNowPlaying: () -> Void
    let onShowQueue: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 外层用 ZStack 不用 Group：Group 上的修饰符会分给每个子视图，没在播时就没有子视图，
        // 收起键盘那层得一直挂着。
        ZStack {
            if isBottomVisible {
                Group {
                    // regular 宽度单独判不出 iPad:大屏机型横屏也是 regular 宽,套上
                    // iPad 那块圆角板会在 440pt 高的视口里显得又厚又空。
                    if sizeClass == .regular && !heightClass.isCompact {
                        PadNowPlayingAccessory(onTap: onPresentNowPlaying)
                    } else {
                        MinimalNowPlayingAccessory(
                            onTap: onPresentNowPlaying,
                            onShowQueue: onShowQueue
                        )
                    }
                }
                .transition(
                    reduceMotion
                        ? .opacity.animation(.easeInOut(duration: 0.15))
                        : .asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity).animation(PMMotion.panel.animation),
                            removal: .move(edge: .bottom).combined(with: .opacity).animation(PMMotion.panel.animation)
                        )
                )
            }
        }
        .pmAnimation(.panel, value: isBottomVisible)
        // 停靠条挂在各页的安全区边上，停靠键盘一弹就会被顶到键盘上面压住列表(搜索页、
        // 设置的搜索框)。键盘停靠期间收起，与标准模式里被键盘盖住的迷你条看着一样。
        .collapsesWhileKeyboardDocked()
    }
}

/// Keeps the top chrome mounted while its occupied height animates. Removing
/// the view outright makes a completed navigation pop push the root page down
/// in a separate layout pass.
private struct MinimalNavigationChromeLayout: Layout {
    var visibility: CGFloat

    var animatableData: CGFloat {
        get { visibility }
        set { visibility = newValue }
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let fullSize = subview.sizeThatFits(proposal)
        return CGSize(
            width: proposal.width ?? fullSize.width,
            height: fullSize.height * clampedVisibility
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        let contentProposal = ProposedViewSize(width: bounds.width, height: nil)
        let fullSize = subview.sizeThatFits(contentProposal)
        let travel = min(14, fullSize.height * 0.16)
        subview.place(
            at: CGPoint(
                x: bounds.minX,
                y: bounds.minY - travel * (1 - clampedVisibility)
            ),
            anchor: .topLeading,
            proposal: contentProposal
        )
    }

    private var clampedVisibility: CGFloat {
        min(max(visibility, 0), 1)
    }
}
#endif
