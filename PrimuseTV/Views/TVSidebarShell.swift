#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 系统侧栏里选中的是哪一行。设置和 tvOS 26 上的「正在播放」那一行都不是一级页,不塞进 `TVTabBarItem`。
enum TVSidebarSelection: Hashable {
    case page(TVTabBarItem)
    case settings
    /// tvOS 26 上搜索下面那一行:选中时打开播放页,选中项不变。
    case nowPlaying
}

/// 侧栏里各行的无障碍编号。界面测试按它找,焦点监视也靠这个前缀认出侧栏(见 `TVSidebarFocusMonitor`)。
enum TVSidebarShellIdentifier {
    static let prefix = "tv.sidebar."

    static func make(_ name: String) -> String { prefix + name }
}

extension EnvironmentValues {
    /// 这一页挂在系统侧栏的 `TabView` 里(不是经典顶栏下面,也不是弹出来的整页)。
    @Entry var tvUsesSystemSidebar = false
}

extension TVSpace {
    /// 侧栏里的页面顶部只留焦点放大的余量:系统已经给左上角那枚标签让了安全区。
    static let sidebarPageTop: CGFloat = 8
}

/// 一级页的内边距(`tvPage()`):顶部在经典顶栏下留 `pageTop`,在系统侧栏里只留 `sidebarPageTop`。
struct TVPageInsets: ViewModifier {
    @Environment(\.tvUsesSystemSidebar) private var usesSystemSidebar

    func body(content: Content) -> some View {
        content
            .padding(.top, usesSystemSidebar ? TVSpace.sidebarPageTop : TVSpace.pageTop)
            .padding(.bottom, TVSpace.pageBottom)
            .padding(.horizontal, TVSpace.pageH)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 自己排页面、不走 `tvPage()` 的几页用的页顶内边距:`extra` 是在页顶之外多留的。
private struct TVPageTopInset: ViewModifier {
    let extra: CGFloat
    @Environment(\.tvUsesSystemSidebar) private var usesSystemSidebar

    func body(content: Content) -> some View {
        content.padding(.top, (usesSystemSidebar ? TVSpace.sidebarPageTop : TVSpace.pageTop) + extra)
    }
}

extension View {
    func tvPageTop(extra: CGFloat = 0) -> some View {
        modifier(TVPageTopInset(extra: extra))
    }
}

/// 系统侧栏(tvOS 26 起 `TabView` 的 `.sidebarAdaptable`):进内容时收成左上角一枚标签,按返回展开。
///
/// 从上到下:搜索(固定在最上面,不看「顶栏菜单」里的显隐)、tvOS 26 上正在播放时的一行、
/// 按「顶栏菜单」排的各页(电台、有声按有没有内容)、设置。tvOS 27 起「正在播放」改成侧栏底部的卡片
/// (`TVSidebarNowPlayingFooter`);侧栏收起时每页右上角另有一枚(`TVSidebarNowPlayingPillOverlay`)。
/// 系统的 `TabView` 换页不拆旧页:访问过的页一直留着。
@available(tvOS 26.0, *)
struct TVSidebarShell<Page: View, Settings: View>: View {
    /// 搜索、设置以外此刻该出现的页,顺序即显示顺序。
    let pages: [TVTabBarItem]
    @Binding var selection: TVSidebarSelection
    /// 根视图自己的弹层开着(子页面弹出的整页、设置、换样式提示、验证码):防误退让开。
    let ownModalActive: Bool
    var onOpenPlayer: () -> Void
    @ViewBuilder var page: (TVTabBarItem) -> Page
    @ViewBuilder var settings: () -> Settings
    @Environment(TVStore.self) private var store

    var body: some View {
        let nowPlayingTitle = showsNowPlayingRow && store.hasNowPlaying
            ? (store.liveRadioTrack ?? store.nowPlayingItemText.title) : nil
        TabView(selection: Binding(get: { selection }, set: select)) {
            Tab(value: TVSidebarSelection.page(.search), role: .search) {
                page(.search).modifier(TVSidebarNowPlayingPillOverlay(action: onOpenPlayer))
            }
            .accessibilityIdentifier(TVSidebarShellIdentifier.make(TVTabBarItem.search.rawValue))
            if let nowPlayingTitle {
                Tab(value: TVSidebarSelection.nowPlaying) {
                    Color.clear
                } label: {
                    Label(nowPlayingTitle, systemImage: "waveform")
                }
                .accessibilityIdentifier(TVSidebarShellIdentifier.make("nowPlaying"))
            }
            ForEach(pages, id: \.self) { item in
                Tab(value: TVSidebarSelection.page(item)) {
                    page(item).modifier(TVSidebarNowPlayingPillOverlay(action: onOpenPlayer, reachesFromBelow: item == .home))
                } label: {
                    Label(item.tvTitle, systemImage: item.tvIcon)
                }
                .accessibilityIdentifier(TVSidebarShellIdentifier.make(item.rawValue))
            }
            Tab(value: TVSidebarSelection.settings) {
                settings().modifier(TVSidebarNowPlayingPillOverlay(action: onOpenPlayer))
            } label: {
                Label(String(localized: "settings_title"), systemImage: "gearshape")
            }
            .accessibilityIdentifier(TVSidebarShellIdentifier.make("settings"))
        }
        .tabViewStyle(.sidebarAdaptable)
        .modifier(TVSidebarNowPlayingFooter(action: onOpenPlayer))
        .modifier(TVSidebarExitGuardModifier(ownModalActive: ownModalActive))
        .environment(\.tvUsesSystemSidebar, true)
        .onAppear {
            TVSidebarExitController.shared.setSidebarActive(true)
            TVSidebarFocusMonitor.start()
        }
        .onDisappear {
            TVSidebarFocusMonitor.stop()
            TVSidebarExitController.shared.setSidebarActive(false)
        }
    }

    /// tvOS 27 起「正在播放」在侧栏底部的卡片里,不再占一行。
    private var showsNowPlayingRow: Bool {
        if #available(tvOS 27.0, *) { return false }
        return true
    }

    /// 选中「正在播放」那一行只打开播放页,选中项留在原来那一页上。
    private func select(_ next: TVSidebarSelection) {
        if next == .nowPlaying {
            onOpenPlayer()
            return
        }
        selection = next
    }
}
#endif
