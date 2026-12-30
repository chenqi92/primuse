#if os(iOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit

extension SidebarItem {
    /// iPad 侧栏里资料库子页交给 `LibraryReadyContent` 的分类:决定这一页的就绪规则(读目录的页面不等歌曲模型)
    /// 与准备中的那张预览。每个子页与 iPhone 上同一分类同一条规则 —— 以前 MV 子页没给分类,在 iPad 上成了
    /// 还要整库数组的页面(U11)。「为你推荐」从 R2 起也给:推荐页读曲库目录,不给分类就还是等歌曲模型的页面;收藏不走子页。
    var librarySubpaneSection: LibrarySection? {
        switch self {
        case .libraryFolders: .folders
        case .libraryStatistics: .statistics
        case .librarySongs: .songs
        case .librarySpokenWord: .spokenWord
        case .libraryAlbums: .albums
        case .libraryArtists: .artists
        case .libraryGenres: .genres
        case .libraryPlaylists: .playlists
        case .libraryRadio: .radio
        case .libraryReleaseDate: .releaseDate
        case .libraryPodcasts: .podcasts
        case .libraryAmbient: .ambient
        case .libraryMusicVideos: .musicVideos
        case .libraryRecommendations: .recommendations
        case .home, .library, .libraryFavorites, .search, .settings: nil
        }
    }

    /// 这一行是资料库里的哪一类。「资料库」那一行是总览，不属于哪一类。
    var librarySection: LibrarySection? {
        self == .libraryFavorites ? .favorites : librarySubpaneSection
    }
}

extension EnvironmentValues {
    /// 宽窗口里用不用侧栏。为空时按设备来，只有 iPad 用；测试在 iPhone 模拟器上用它摆出 iPad 的布局。
    @Entry var allowsSidebarLayout: Bool? = nil
}

// MARK: - 侧栏选哪一项

/// 换栏目会重建详情栏。在切换期间先保留选中的行，避免每次经过一页都触发 AppStorage 通知。
struct SidebarSelectionState: Equatable {
    struct Change: Equatable {
        let source: SidebarItem
        let destination: SidebarItem
    }

    private(set) var pending: Change?

    func selection(stored: SidebarItem) -> SidebarItem {
        guard let pending, pending.source == stored else { return stored }
        return pending.destination
    }

    @MainActor
    mutating func select(_ item: SidebarItem, stored: Binding<SidebarItem>, afterTransition: Bool = false) {
        let source = stored.wrappedValue
        pending = afterTransition && source != item ? Change(source: source, destination: item) : nil
        if !afterTransition, source != item { stored.wrappedValue = item }
    }

    @MainActor
    mutating func commit(to stored: Binding<SidebarItem>) {
        guard let change = pending else { return }
        pending = nil
        // 其他窗口已另选一页时，旧窗口的延迟保存不能把它改回去。
        guard stored.wrappedValue == change.source else { return }
        stored.wrappedValue = change.destination
    }
}

extension ContentView {
    var sidebarSelection: SidebarItem {
        get { sidebarChoice.selection(stored: storedSidebarItem) }
        nonmutating set { sidebarChoice.select(newValue, stored: $storedSidebarItem) }
    }

    private func saveSidebarSelection() {
        if sidebarChoice.pending != nil { sidebarChoice.commit(to: $storedSidebarItem) }
    }

    /// 侧栏里的一行。
    func sidebarRow(_ item: SidebarItem) -> some View {
        Label(String(localized: item.titleKey), systemImage: item.icon)
            .background {
                SidebarReselectProbe(isCurrent: item == sidebarSelection) { detailPages.returnToRoot() }
            }
            .tag(item as SidebarItem?)
    }

    /// 侧栏、快捷键换到另一项：打开的总是那一项自己的第一页。
    func chooseSidebarItem(_ item: SidebarItem) {
        // 列表自己也会把当前这一项再写一遍，那不是用户点的；真点了当前这一行由 `SidebarReselectProbe` 报上来。
        // 弹着编辑页、底下还留着原来那一项时，侧栏点不到，写进来的也是列表自己。
        guard item != sidebarSelection, !detailPages.holdsShownItem else { return }
        // 「资料库」那一行就是总览，不接着停在上次从总览点进去的那一页；还没来得及打开的跳转也不再算数。
        libraryDeepLink = item == .library ? .root : nil
        // 从侧栏点「搜索」进来就直接弹出键盘。
        guard item != .search else { return openSearch() }
        // 同属资料库的子栏目也会更换详情页，给它和跨标签切换一样的布局时间。
        TabSwitchFadeThrough.reserveContentSwitch()
        selectTab(item.rawValueTab, afterTransition: true)
        sidebarChoice.select(item, stored: $storedSidebarItem, afterTransition: true)
    }

    /// 详情栏里摆哪一项，侧栏里亮着的也是它。平时就是 `sidebarSelection`；上面正弹着编辑页、确认框时先留着原来那一项，
    /// 等它关掉再换：底下那一页一没，弹着的也跟着没了，写到一半的内容连问都不问。
    var shownDetailItem: SidebarItem {
        _ = detailItemReleases
        return SidebarItem(rawValue: detailPages.itemToShow(for: sidebarSelection.rawValue)) ?? sidebarSelection
    }

    /// 垫在分栏外面、一直摆着的一层空白：详情栏的根页被点进去的页盖住时不一定更新，换项的事都挂在这里。
    /// 认详情栏那条栈也在这里：窗口拖宽时一上来就停在点进去的那一页，根页从没露过面，挂在根页上就找不到。
    func sidebarFollower(showing shown: SidebarItem, sceneActive: Bool) -> some View {
        let change = sidebarChoice.pending
        return Color.clear
            .navigationStackPages(detailPages)
            .onAppear(perform: alignSidebarWithSelectedTab)
            .onChange(of: shown) { _, item in sidebarItemDidChange(to: item) }
            .task(id: shown == sidebarSelection) { await showSelectedItemOnceUncovered() }
            .task(id: change) {
                guard change != nil else { return }
                await UserScrollActivityMonitor.shared.waitUntilSettled()
                guard !Task.isCancelled, change == sidebarChoice.pending else { return }
                saveSidebarSelection()
            }
            .onChange(of: storedSidebarItem) { _, item in
                if let pending = sidebarChoice.pending, pending.source != item { saveSidebarSelection() }
            }
            .onChange(of: sceneActive) { _, active in if !active { saveSidebarSelection() } }
            .onDisappear(perform: saveSidebarSelection)
    }

    /// 还留着原来那一项时，等上面弹着的关掉，再让详情栏换过去。
    private func showSelectedItemOnceUncovered() async {
        while detailPages.holdsShownItem, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            if !detailPages.isUnderPresentation { detailItemReleases += 1 }
        }
    }

    /// 详情栏换到了另一项，不管是点的、快捷键选的，还是「在资料库中显示」这类跳转带过来的。
    func sidebarItemDidChange(to item: SidebarItem) {
        let activatesSearchField = item == .search && searchFieldAwaitsRoot
        searchFieldAwaitsRoot = false
        // 换一项只换了详情栏最底下的根页。点进去的文件夹这些不在路径里的页系统不退，还盖在上面（#658）。
        // 搜索的路径留在外面：窄窗口里从结果点进去的页，拖宽以后接着开着，不算上一项留下来的。
        detailPages.rootDidChange(to: item.rawValue, keeping: item == .search ? searchPath.count : 0) {
            // 窗口拖窄、换成标签栏以后，资料库还开在这一类。退掉的页临走可能又记下了自己，等它们走完再写。
            if let section = item.librarySection { standardLibraryPageID = "section:\(section.rawValue)" }
            if activatesSearchField { searchFieldActivationRequested = true }
        }
    }

    /// 窄窗口里换过标签、又拖宽成侧栏布局：选中的那一行跟着标签走，不停在上一次宽窗口里的那一行。
    func alignSidebarWithSelectedTab() {
        if sidebarSelection.rawValueTab != selectedTab { synchronizeSidebarForCurrentSelection() }
    }
}

#if DEBUG
/// 测试用：替人点那些在测试窗口里点不到的地方。只有测试摆出来的那一份听（它给了 `allowsSidebarLayout`），App 自己的窗口不跟着动。
enum EntryDebugCommand {
    /// 在搜索结果里点开一张专辑，不用先备好搜索索引。
    case openSearchResult(Album)
    /// 点名要去搜索：主屏幕快捷菜单、⌘F、播放页上的键、极简模式的放大镜都走这一处。
    case goToSearch
    /// 点名要去设置：⌘,、播放页上的键。
    case goToSettings

    static let notification = Notification.Name("primuse.debug.entryCommand")

    @MainActor
    func post() {
        NotificationCenter.default.post(name: Self.notification, object: self)
    }
}

struct EntryDebugCommands: ViewModifier {
    let perform: (EntryDebugCommand) -> Void
    @Environment(\.allowsSidebarLayout) private var testLayout

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: EntryDebugCommand.notification)) { note in
            guard testLayout != nil, let command = note.object as? EntryDebugCommand else { return }
            perform(command)
        }
    }
}

extension ContentView {
    func perform(_ command: EntryDebugCommand) {
        switch command {
        case .openSearchResult(let album): searchPath.append(album)
        case .goToSearch: openSearch()
        case .goToSettings: openSettings()
        }
    }
}
#endif

/// 侧栏当前那一行上的旁听。`List(selection:)` 里再点一下已经选中的行，选中项没变，页面收不到；
/// 系统 App 这时回到这一栏的最上面，这里在那一行的单元格上另听一下点按。
/// 不取消触摸、不和别的手势抢，选行照旧由列表自己做；不是当前的那一行根本不接触摸。
struct SidebarReselectProbe: UIViewRepresentable {
    let isCurrent: Bool
    let onReselect: @MainActor () -> Void

    func makeUIView(context: Context) -> ProbeView { ProbeView(frame: .zero) }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.isCurrent = isCurrent
        view.onReselect = onReselect
        view.listen()
    }

    static func dismantleUIView(_ view: ProbeView, coordinator: ()) {
        view.stopListening()
    }

    final class ProbeView: UIView, UIGestureRecognizerDelegate {
        fileprivate(set) var isCurrent = false
        fileprivate var onReselect: @MainActor () -> Void = {}
        private(set) weak var row: UIView?
        private let tap = UITapGestureRecognizer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            tap.addTarget(self, action: #selector(rowTapped))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stopListening() } else { listen() }
        }

        /// 单元格会换着用：每次更新都看一眼现在在哪一格里。
        fileprivate func listen() {
            guard window != nil else { return }
            var cell = superview
            while let view = cell, !(view is UICollectionViewCell), !(view is UITableViewCell) { cell = view.superview }
            guard cell !== row else { return }
            stopListening()
            cell?.addGestureRecognizer(tap)
            row = cell
        }

        fileprivate func stopListening() {
            row?.removeGestureRecognizer(tap)
            row = nil
        }

        @objc func rowTapped() {
            guard isCurrent else { return }
            onReselect()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            isCurrent
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }
    }
}
#endif
