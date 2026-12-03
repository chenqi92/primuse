#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

@MainActor
final class IOSKeyboardWindowBox {
    weak var window: UIWindow?
}

private struct IOSKeyboardWindowObserver: UIViewRepresentable {
    let windowBox: IOSKeyboardWindowBox

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak windowBox] window in
            windowBox?.window = window
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onWindowChange = { [weak windowBox] window in
            windowBox?.window = window
        }
        windowBox.window = uiView.window
    }

    final class ProbeView: UIView {
        var onWindowChange: (@MainActor (UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }
}

struct IOSKeyboardSceneBridge: ViewModifier {
    let onFocusSearch: @MainActor () -> Void
    let onOpenSettings: @MainActor () -> Void
    let onSelectTab: @MainActor (Int) -> Void
    let onToggleNowPlaying: @MainActor () -> Void
    let onToggleQueue: @MainActor (UIWindow?) -> Void
    let onToggleLike: @MainActor (NowPlayingLibraryActions) -> Void
    let onNavigateBack: @MainActor (UIWindow?) -> Void

    @State private var windowBox = IOSKeyboardWindowBox()
    @State private var libraryActions = NowPlayingLibraryActions()

    func body(content: Content) -> some View {
        content
            .environment(libraryActions)
            .nowPlayingLibraryActionAlert(libraryActions)
            .background(IOSKeyboardWindowObserver(windowBox: windowBox))
            .focusedSceneValue(
                \.iosKeyboardSceneActions,
                IOSKeyboardSceneActions(
                    windowProvider: { windowBox.window },
                    focusSearch: onFocusSearch,
                    openSettings: onOpenSettings,
                    selectTab: onSelectTab,
                    toggleNowPlaying: onToggleNowPlaying,
                    toggleQueue: { onToggleQueue(windowBox.window) },
                    toggleLike: { onToggleLike(libraryActions) },
                    navigateBack: { onNavigateBack(windowBox.window) }
                )
            )
            .onAppear {
                IOSKeyboardTextInputObserver.shared.startIfNeeded()
                IOSKeyboardHardwareKeyObserver.shared.startIfNeeded()
            }
    }
}

@MainActor
enum IOSKeyboardNavigationHierarchy {
    static func deepestPoppableNavigationController(
        from root: UIViewController
    ) -> UINavigationController? {
        var controllers: [ObjectIdentifier: UINavigationController] = [:]
        let tree = buildNode(from: root, registry: &controllers)
        guard case .pop(let id) = IOSKeyboardCommandPolicy.popTarget(in: tree) else {
            return nil
        }
        return controllers[id]
    }

    static func hasActiveModalPresentation(from root: UIViewController) -> Bool {
        if root.isBeingPresented || root.isBeingDismissed {
            return true
        }
        var controllers: [ObjectIdentifier: UINavigationController] = [:]
        let tree = buildNode(from: root, registry: &controllers)
        return IOSKeyboardCommandPolicy.hasActiveModal(in: tree)
    }

    static func hasNestedModalPresentation(from root: UIViewController) -> Bool {
        var controllers: [ObjectIdentifier: UINavigationController] = [:]
        let tree = buildNode(from: root, registry: &controllers)
        return IOSKeyboardCommandPolicy.modalDepth(in: tree) > 1
    }

    private static func buildNode(
        from controller: UIViewController,
        registry: inout [ObjectIdentifier: UINavigationController]
    ) -> IOSKeyboardNavigationNode<ObjectIdentifier> {
        let presentedNode: IOSKeyboardNavigationNode<ObjectIdentifier>?
        if let presented = controller.presentedViewController, !presented.isBeingDismissed {
            presentedNode = buildNode(from: presented, registry: &registry)
        } else {
            presentedNode = nil
        }

        if let tabBar = controller as? UITabBarController {
            let selected = tabBar.selectedViewController.map {
                buildNode(from: $0, registry: &registry)
            }
            let others = (tabBar.viewControllers ?? [])
                .filter { $0 !== tabBar.selectedViewController }
                .map { buildNode(from: $0, registry: &registry) }
            return .tabBar(selectedChild: selected, otherChildren: others, presented: presentedNode)
        }

        if let split = controller as? UISplitViewController {
            let visibleControllers = visibleSplitColumns(in: split)
            let visibleIDs = Set(visibleControllers.map(ObjectIdentifier.init))
            let visibleNodes = visibleControllers.map { buildNode(from: $0, registry: &registry) }
            let hiddenNodes = split.viewControllers
                .filter { !visibleIDs.contains(ObjectIdentifier($0)) }
                .map { buildNode(from: $0, registry: &registry) }
            return .split(visibleChildren: visibleNodes, hiddenChildren: hiddenNodes, presented: presentedNode)
        }

        if let nav = controller as? UINavigationController {
            let id = ObjectIdentifier(nav)
            registry[id] = nav
            let topNode = nav.topViewController.map { buildNode(from: $0, registry: &registry) }
            return .navigation(
                id: id,
                canPop: nav.viewControllers.count > 1,
                topChild: topNode,
                presented: presentedNode
            )
        }

        if let page = controller as? UIPageViewController {
            let visiblePages = (page.viewControllers ?? []).map {
                buildNode(from: $0, registry: &registry)
            }
            return .container(children: visiblePages, presented: presentedNode)
        }

        let visibleChildren = controller.children
            .filter { $0.viewIfLoaded?.isHidden != true }
            .map { buildNode(from: $0, registry: &registry) }
        return .container(children: visibleChildren, presented: presentedNode)
    }

    private static func visibleSplitColumns(in split: UISplitViewController) -> [UIViewController] {
        if split.isCollapsed {
            if let compact = split.viewController(for: .compact) {
                return [compact]
            }
            if let last = split.viewControllers.last {
                return [last]
            }
            return []
        }

        let orderedColumns: [UISplitViewController.Column]
        switch split.displayMode {
        case .secondaryOnly:
            orderedColumns = [.secondary]
        case .oneBesideSecondary, .oneOverSecondary:
            orderedColumns = split.style == .tripleColumn
                ? [.secondary, .supplementary]
                : [.secondary, .primary]
        case .twoBesideSecondary, .twoOverSecondary, .twoDisplaceSecondary, .automatic:
            orderedColumns = [.secondary, .supplementary, .primary]
        @unknown default:
            orderedColumns = [.secondary, .supplementary, .primary]
        }

        var result: [UIViewController] = []
        var seen: Set<ObjectIdentifier> = []
        for column in orderedColumns {
            guard let candidate = split.viewController(for: column) else { continue }
            if seen.insert(ObjectIdentifier(candidate)).inserted {
                result.append(candidate)
            }
        }
        if result.isEmpty {
            return Array(split.viewControllers.reversed())
        }
        return result
    }
}

extension ContentView {
    func handleIOSKeyboardFocusSearch() {
        showNowPlaying = false
        showsKeyboardQueue = false
        showsMinimalQueue = false
        if IOSKeyboardCommandPolicy.shouldActivateSearchField(
            searchTabHostsSearchField: searchTabHostsSearchField
        ) {
            searchFieldActivationRequested = true
        }
        selectMinimalPage(.search)
    }

    func handleIOSKeyboardOpenSettings() {
        showNowPlaying = false
        showsKeyboardQueue = false
        showsMinimalQueue = false
        selectMinimalPage(.settings)
    }

    func handleIOSKeyboardSelectTab(_ index: Int) {
        showNowPlaying = false
        showsKeyboardQueue = false
        showsMinimalQueue = false
        switch AppTabSelectionPolicy.resolve(index) {
        case AppNavigationTab.home.rawValue:
            selectMinimalPage(.home)
        case AppNavigationTab.library.rawValue:
            if navigationMode == .minimal {
                selectMinimalPage(.librarySection(minimalLibrarySection ?? .songs))
            } else {
                selectTab(1)
                sidebarSelection = .library
            }
        case AppNavigationTab.search.rawValue:
            handleIOSKeyboardFocusSearch()
        case AppNavigationTab.settings.rawValue:
            handleIOSKeyboardOpenSettings()
        default:
            break
        }
    }

    func handleIOSKeyboardToggleNowPlaying() {
        showsKeyboardQueue = false
        showsMinimalQueue = false
        if showNowPlaying {
            showNowPlaying = false
        } else if player.currentSong != nil {
            presentNowPlaying()
        }
    }

    func handleIOSKeyboardToggleQueue(in window: UIWindow?) {
        if showsMinimalQueue {
            showsMinimalQueue = false
            return
        }
        let hasOtherPresentedModal = supplementaryTab != nil
            || showSleepTimerSheet
            || showInitialOnboarding
            || autoYearlyReport != nil
            || Self.hasActiveModalPresentation(in: window)
        showsKeyboardQueue = IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: showsKeyboardQueue,
            hasQueueContent: player.currentSong != nil || !player.queueEntries.isEmpty,
            hasOtherPresentedModal: hasOtherPresentedModal
        )
    }

    func handleIOSKeyboardToggleLike(using libraryActions: NowPlayingLibraryActions) {
        guard IOSKeyboardCommandPolicy.canToggleLike(
            hasCurrentSong: player.currentSong != nil,
            isLiveRadio: player.isLiveRadio
        ), let song = player.currentSong, !libraryActions.isBusy else { return }
        if PodcastPlaybackSong.isEpisode(song) {
            player.toggleLikeForCurrentPodcastEpisode()
            return
        }
        let liked = NowPlayingLibraryActions.isLiked(song, library: library)
        let targetLibrary = library
        Task {
            _ = await libraryActions.perform(
                .like(!liked),
                song: song,
                library: targetLibrary
            )
        }
    }

    func handleIOSKeyboardNavigateBack(in window: UIWindow?) {
        if showsKeyboardQueue {
            showsKeyboardQueue = false
            return
        }
        if showsMinimalQueue {
            showsMinimalQueue = false
            return
        }
        if Self.hasActiveModalPresentation(in: window) {
            if Self.popActiveNavigationController(in: window) {
                return
            }
            if supplementaryTab != nil, !Self.hasNestedModalPresentation(in: window) {
                supplementaryTab = nil
            }
            return
        }
        if showNowPlaying {
            showNowPlaying = false
            return
        }
        _ = Self.popActiveNavigationController(in: window)
    }

    private static func resolvedRootViewController(in window: UIWindow?) -> UIViewController? {
        if let root = window?.rootViewController {
            return root
        }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
    }

    private static func hasActiveModalPresentation(in window: UIWindow?) -> Bool {
        guard let root = resolvedRootViewController(in: window) else { return false }
        return IOSKeyboardNavigationHierarchy.hasActiveModalPresentation(from: root)
    }

    private static func hasNestedModalPresentation(in window: UIWindow?) -> Bool {
        guard let root = resolvedRootViewController(in: window) else { return false }
        return IOSKeyboardNavigationHierarchy.hasNestedModalPresentation(from: root)
    }

    @discardableResult
    private static func popActiveNavigationController(in window: UIWindow?) -> Bool {
        guard let root = resolvedRootViewController(in: window),
              let nav = IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: root) else {
            return false
        }
        nav.popViewController(animated: true)
        return true
    }
}
#endif
