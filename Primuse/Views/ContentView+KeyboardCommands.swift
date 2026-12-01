#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

struct IOSKeyboardCommandReceiver: ViewModifier {
    let onFocusSearch: () -> Void
    let onOpenSettings: () -> Void
    let onSelectTab: (Int) -> Void
    let onToggleNowPlaying: () -> Void
    let onToggleQueue: () -> Void
    let onNavigateBack: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSFocusSearch)) { _ in
                onFocusSearch()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSOpenSettings)) { _ in
                onOpenSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSSelectTab)) { note in
                guard let tab = note.object as? Int else { return }
                onSelectTab(tab)
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSToggleNowPlaying)) { _ in
                onToggleNowPlaying()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSToggleQueue)) { _ in
                onToggleQueue()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseIOSNavigateBack)) { _ in
                onNavigateBack()
            }
    }
}

extension ContentView {
    func handleIOSKeyboardFocusSearch() {
        showNowPlaying = false
        showsKeyboardQueue = false
        if navigationMode == .minimal {
            selectMinimalPage(.search)
        } else {
            searchFieldActivationRequested = true
            selectTab(AppNavigationTab.search.rawValue)
            sidebarSelection = .search
        }
    }

    func handleIOSKeyboardOpenSettings() {
        showNowPlaying = false
        showsKeyboardQueue = false
        if navigationMode == .minimal {
            selectMinimalPage(.settings)
        } else {
            selectTab(AppNavigationTab.settings.rawValue)
            sidebarSelection = .settings
        }
    }

    func handleIOSKeyboardSelectTab(_ index: Int) {
        showNowPlaying = false
        showsKeyboardQueue = false
        switch AppTabSelectionPolicy.resolve(index) {
        case AppNavigationTab.home.rawValue:
            if navigationMode == .minimal {
                selectMinimalPage(.home)
            } else {
                selectTab(0)
                sidebarSelection = .home
            }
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
        if showNowPlaying {
            showNowPlaying = false
        } else if player.currentSong != nil {
            presentNowPlaying()
        }
    }

    func handleIOSKeyboardToggleQueue() {
        guard player.currentSong != nil || !player.queueEntries.isEmpty || showsKeyboardQueue else {
            return
        }
        showsKeyboardQueue.toggle()
    }

    func handleIOSKeyboardNavigateBack() {
        if showsKeyboardQueue {
            showsKeyboardQueue = false
            return
        }
        if showNowPlaying {
            showNowPlaying = false
            return
        }
        if supplementaryTab != nil {
            supplementaryTab = nil
            return
        }
        Self.popActiveNavigationController()
    }

    private static func popActiveNavigationController() {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let root = keyWindow?.rootViewController else { return }
        if let nav = deepestPoppableNavigationController(from: root) {
            nav.popViewController(animated: true)
        }
    }

    private static func deepestPoppableNavigationController(
        from controller: UIViewController
    ) -> UINavigationController? {
        if let presented = controller.presentedViewController,
           let nav = deepestPoppableNavigationController(from: presented) {
            return nav
        }
        for child in controller.children.reversed() {
            if let nav = deepestPoppableNavigationController(from: child) {
                return nav
            }
        }
        if let nav = controller as? UINavigationController, nav.viewControllers.count > 1 {
            return nav
        }
        return nil
    }
}
#endif
