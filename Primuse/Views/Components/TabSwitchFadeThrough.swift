#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 切页时写偏好会唤醒已访问页面的 AppStorage。选中状态立即生效，连续点按只在停稳后写一次。
@MainActor @Observable
final class AppTabSelection {
    private(set) var pending: Change?
    private var committed: Int?
}

extension AppTabSelection {
    struct Change: Equatable {
        let source: Int
        let destination: Int
    }

    static let key = "primuse.navigation.selectedTab.v1"
    private(set) static weak var latest: AppTabSelection?

    func value(stored: Int) -> Int {
        // 导航回调可能保留上一次渲染的 AppStorage，落盘后仍要读到最新选择。
        pending?.destination ?? committed ?? stored
    }

    func select(_ tab: Int, stored: Binding<Int>, afterTransition: Bool = false) {
        Self.latest = self
        let source = committed ?? stored.wrappedValue
        if afterTransition, tab != source {
            pending = Change(source: source, destination: tab)
        } else {
            committed = tab
            pending = nil
            if source != tab { stored.wrappedValue = tab }
        }
    }

    func restore(_ tab: Int) {
        if committed != tab { committed = tab }
        if let pending, pending.source != tab { self.pending = nil }
    }

    func flush(to stored: Binding<Int>) {
        guard let pending else { return }
        // 另一窗口或外部导航已改过选择时，以它为准。
        let current = stored.wrappedValue
        guard current == pending.source else { restore(current); return }
        committed = pending.destination
        self.pending = nil
        stored.wrappedValue = pending.destination
    }
}

struct TabSelectionObserver: View {
    let selection: AppTabSelection
    @Binding var stored: Int
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let change = selection.pending
        Color.clear.frame(width: 0, height: 0)
            .task(id: change) {
                guard change != nil else { return }
                await UserScrollActivityMonitor.shared.waitUntilSettled()
                guard !Task.isCancelled, change == selection.pending else { return }
                selection.flush(to: $stored)
            }
            .onChange(of: stored) { _, tab in selection.restore(tab) }
            .onChange(of: phase) { _, phase in if phase != .active { selection.flush(to: $stored) } }
            .onDisappear { selection.flush(to: $stored) }
    }
}

/// Binding 初始化会读取当前标签，将这次观察限制在 TabView 内。
struct TabSelectionHost<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

/// 标签换页会让旧页的缩略图一起消失。短时间切回时保留原图层，普通列表滚出仍立即释放。
@MainActor
final class TabThumbnailRelease {
    static let shared = TabThumbnailRelease()
    // 首页轮播卡比列表图标大，按原来 48 张 256² RGBA 图的总量共用额度。
    private static let byteLimit = 48 * 256 * 256 * 4
    private var bytes = 0
    private var deadline: ContinuousClock.Instant?
    private typealias Batch = [ObjectIdentifier: (bytes: Int, release: () -> Void)]
    private var pending: Batch = [:]
    private var draining: Batch?
    private var cleanup: Task<Void, Never>?

    func begin() {
        deadline = .now + .seconds(TabSwitchTransitionPolicy.fadeOutDuration + TabSwitchTransitionPolicy.fadeInDuration)
        // 连续横拖时，从最后一次换页算释放上限，避免刚切回就批量清空缩略图。
        if cleanup != nil {
            cleanup?.cancel()
            cleanup = nil
            if !pending.isEmpty { scheduleCleanup() }
        }
    }

    func postpone(_ owner: AnyObject, image: UIImage, release: @escaping () -> Void) -> Bool {
        cancel(owner)
        guard let deadline, ContinuousClock.now < deadline, pending.count + (draining?.count ?? 0) < 48,
              let bitmap = image.cgImage, max(bitmap.width, bitmap.height) <= 768 else { return false }
        let cost = bitmap.bytesPerRow * bitmap.height
        guard cost <= Self.byteLimit - bytes else { return false }
        pending[ObjectIdentifier(owner)] = (cost, release)
        bytes += cost
        if cleanup == nil { scheduleCleanup() }
        return true
    }

    private func scheduleCleanup() {
        cleanup = Task { @MainActor [weak self] in
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 2)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func cancel(_ owner: AnyObject) {
        guard !pending.isEmpty || draining != nil else { return }
        let key = ObjectIdentifier(owner)
        if let entry = pending.removeValue(forKey: key) ?? draining?.removeValue(forKey: key) {
            bytes -= entry.bytes
        }
    }

    func flush() {
        guard draining == nil else { return }
        cleanup?.cancel()
        cleanup = nil
        deadline = nil
        // 释放回调中可能切回或再次离屏。未执行项仍可取消，同一封面重新登记时只进下一批。
        draining = pending
        pending = [:]
        defer { draining = nil }
        while let entry = draining?.popFirst()?.value {
            bytes -= entry.bytes
            entry.release()
        }
    }
}

/// 底部标签换页的「淡出淡入」（规则见 `TabSwitchTransitionPolicy`）：换之前截下旧页盖住内容区，换完旧页先淡出，
/// 新页随后淡入并从略小一点放大到原大。系统的标签页（`TabView`）本身换页没有过渡。
///
/// 盖的是标签子页底部安全区以上那一块：标签栏、iOS 26 的底部附件（迷你播放条）、更早系统上让出来的迷你条位置都在
/// 安全区里，不进截图，换页时不闪。动画在合成器里跑：新页第一次建得慢时旧页一直盖着，建好后照样走完。
@MainActor
enum TabSwitchFadeThrough {
    /// 各窗口里标签页根上的锚点（iPad 多窗口时各有一个），从它找到窗口和标签控制器。
    private static let anchors = NSHashTable<UIView>.weakObjects()
    private static weak var pendingCover: UIView?

    static func attach(_ anchor: UIView) {
        anchors.add(anchor)
    }

    /// 用户点了另一个标签、真的换页之前调用。
    static func begin(from: Int, to: Int) {
        pendingCover?.removeFromSuperview()
        pendingCover = nil
        if from != to {
            TabThumbnailRelease.shared.begin()
        }
        guard TabSwitchTransitionPolicy.animates(from: from, to: to) else { return }
        let windows = anchors.allObjects.compactMap(\.window)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              let tabs = tabBarController(in: window.rootViewController),
              let outgoing = tabs.selectedViewController?.view else { return }
        let frame = outgoing.convert(outgoing.bounds, to: window)
        let content = CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                             height: frame.height - outgoing.safeAreaInsets.bottom)
        UserScrollActivityMonitor.shared.recordInteraction(
            lasting: TabSwitchTransitionPolicy.fadeOutDuration + TabSwitchTransitionPolicy.fadeInDuration
        )
        guard let cover = PageSwitchCover.cover(content, from: outgoing, in: window) else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        // SwiftUI 可能到下一次布局才把选中页交给 UIKit。等到换页再揭开，取消选择时也要撤掉截图。
        pendingCover = cover
        Task { @MainActor [weak tabs, weak outgoing, weak cover] in
            for _ in 0..<4 {
                guard let cover, cover === pendingCover, cover.window != nil else { return }
                if let incoming = tabs?.selectedViewController?.viewIfLoaded, incoming !== outgoing { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard let cover, cover === pendingCover else { return }
            pendingCover = nil
            PageSwitchCover.fade(cover, duration: TabSwitchTransitionPolicy.fadeOutDuration)
            guard let incoming = tabs?.selectedViewController?.viewIfLoaded, incoming !== outgoing,
                  incoming.window != nil else { return }
            let scale = CGFloat(TabSwitchTransitionPolicy.startScale(reduceMotion: reduceMotion))
            incoming.alpha = 0
            incoming.transform = CGAffineTransform(scaleX: scale, y: scale)
            UIView.animate(
                withDuration: TabSwitchTransitionPolicy.fadeInDuration,
                delay: TabSwitchTransitionPolicy.fadeOutDuration,
                options: [.curveEaseOut, .allowUserInteraction]
            ) {
                incoming.alpha = 1
                incoming.transform = .identity
            } completion: { _ in
                incoming.alpha = 1
                incoming.transform = .identity
            }
        }
    }

    private static func tabBarController(in root: UIViewController?) -> UITabBarController? {
        guard let root else { return nil }
        if let tabs = root as? UITabBarController { return tabs }
        for child in root.children {
            if let tabs = tabBarController(in: child) { return tabs }
        }
        return nil
    }
}

extension View {
    /// 挂在标签页（`TabView`）上：换页时 `TabSwitchFadeThrough` 从这里找到所在的窗口。
    func tabSwitchFadeThroughAnchor() -> some View {
        background { PageSwitchAnchor { TabSwitchFadeThrough.attach($0) } }
    }
}
#endif
