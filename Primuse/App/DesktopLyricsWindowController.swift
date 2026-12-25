#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// 桌面歌词面板的鼠标穿透状态 —— view 侧上报"真的画了东西"的那块区域,
/// controller 侧盯着指针位置决定面板吃不吃鼠标事件。
///
/// 为什么要单开一层:桌面歌词是一块按屏幕宽度算出来的透明 NSPanel (横向
/// 900–1400pt),浮在所有窗口之上。AppKit 没有"按像素穿透"的开关,
/// `ignoresMouseEvents` 只能整窗开关,所以整块透明区域都会把点击吞掉 ——
/// 哪怕用户关掉背板,后面的桌面图标和窗口也点不到。主流桌面歌词
/// (网易云音乐 / QQ 音乐 / LyricsX) 的做法都一样:用鼠标监视器判断指针在
/// 不在歌词上,再动态切 `ignoresMouseEvents`。这里照做。
@MainActor
@Observable
final class DesktopLyricsInteraction {
    static let shared = DesktopLyricsInteraction()
    static let clickThroughKey = "desktopLyricsClickThrough"

    /// 歌词 (连同背板留白) 在面板局部坐标里的矩形,SwiftUI 坐标系:左上原点、
    /// y 向下。`.null` = 还没量出来,这时按整块面板算 —— 宁可暂时不穿透,
    /// 也不能让歌词点不到。背板开没开都照样上报:关掉背板只是不画玻璃,
    /// 字还在原地,指针落到字上就得能浮出工具栏。
    var contentRect: CGRect = .null

    /// 指针是否已经"进入"面板。进入只认 `contentRect` 和右上角把手,离开认
    /// 整块面板 —— 鼠标一碰到歌词,浮出的工具栏、四边缩放热区、拖动就全都
    /// 能用,移出面板之后才重新变回穿透。只由 controller 写。
    var engaged = false

    /// popover 撑开期间强制保持。popover 是另一个窗口,指针移过去时面板
    /// 这边一个事件都收不到,不兜住会被判成"离开"把 chrome 连同 popover
    /// 一起收掉。由 view 写。
    var keepsEngaged = false

    func updateMouseHandling(for panel: NSPanel, clickThrough: Bool, hitTest: () -> Bool) {
        let acceptsMouse = !clickThrough && hitTest()
        if engaged != acceptsMouse { engaged = acceptsMouse }
        if panel.ignoresMouseEvents == acceptsMouse { panel.ignoresMouseEvents = !acceptsMouse }
    }
}

/// Borderless transparent NSPanel that floats over every other window. The
/// SwiftUI content (`DesktopLyricsView`) re-fetches lyrics on song change and
/// follows playback time. Position is persisted via the panel's auto-save
/// frame name so users only have to drag it once per screen layout.
@MainActor
final class DesktopLyricsWindowController {
    nonisolated static let islandVisibleKey = MacLyricsVisibilityPreferences.islandKey

    private var panel: NSPanel?
    private var hostingController: NSViewController?
    private var clickThrough = UserDefaults.standard.bool(forKey: DesktopLyricsInteraction.clickThroughKey)
    private weak var playbackBarWindow: NSWindow?
    private var playbackBarReturn: (frame: NSRect, wasShowing: Bool)?

    private lazy var island: DesktopLyricsIslandController = {
        let island = DesktopLyricsIslandController()
        island.onToggleDesktop = { [weak self] in self?.toggle() }
        island.onClose = { [weak self] in self?.setIslandVisible(false) }
        return island
    }()
    /// didChangeNotification observer token —— 必须持有并在 deinit 注销, 否则
    /// block-based observer 永远不会移除 (内存泄漏)。nonisolated(unsafe): 仅 init
    /// (MainActor) 写、deinit 读, 无并发竞争, 让 Swift 6 的 nonisolated deinit 可访问。
    nonisolated(unsafe) private var preferencesObserver: NSObjectProtocol?
    private var lastKnownLocked = UserDefaults.standard.bool(forKey: "desktopLyricsLocked")

    /// autosave name 带 v2 后缀:之前默认 600x140 太窄会截断长歌词,
    /// 改默认值时换 key 让老用户也跳到新的宽默认值,而不是停在旧
    /// 持久化的 600pt 上看 ... 截断。
    static let frameAutosaveName = "PrimuseDesktopLyrics_v2"

    /// 一次拖动的起点:按下瞬间的鼠标屏幕坐标 + panel 当时的原点。
    /// 每个拖动事件都按"当前鼠标 - 起点鼠标"算绝对位移,而不是累加
    /// SwiftUI 给的 translation —— panel 是跟着手一起走的,窗口坐标系
    /// 里的位移每次都被自身的移动抵消回去,累加的写法会让窗口抖在原地。
    private var dragAnchor: (mouse: NSPoint, origin: NSPoint)?

    /// 鼠标监视器 —— 全局一个 (指针落在别的 app 上) + 本地一个 (落在本 app 上)。
    /// 面板穿透时自己收不到任何鼠标事件,只能靠监视器知道指针走到哪了。
    /// nonisolated(unsafe) 的理由跟 preferencesObserver 一样:只有 MainActor 方法写、
    /// deinit 读,没有并发竞争,但 deinit 是 nonisolated 的。
    nonisolated(unsafe) private var pointerMonitors: [Any] = []

    /// 保险丝。监视器只在系统真的派发了鼠标移动事件时才响:面板穿透时事件
    /// 落到下面那个窗口上,如果那恰好是本 app 里一个没开
    /// `acceptsMouseMovedEvents` 的窗口,系统压根不会生成事件,穿透状态就会
    /// 停在旧值、歌词再也点不回来。低频轮一次兜住,tolerance 拉满让系统合并
    /// 唤醒。
    nonisolated(unsafe) private var pointerTimer: Timer?

    /// 直接读 UserDefaults 而不是 @AppStorage 包装,因为这个类不是
    /// SwiftUI View,@AppStorage 的"自动跟随"在非 View 上下文里
    /// 不一定每次都拿到最新值。
    private var isLockedNow: Bool {
        UserDefaults.standard.bool(forKey: "desktopLyricsLocked")
    }

    /// 主屏可见区域 —— 拿不到就按 1440×900 这块最常见的笔记本屏算。
    private static var referenceScreen: NSRect {
        NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// 横向布局 (single/dual) 默认尺寸 —— 参考主流桌面歌词软件的宽度习惯
    /// (网易云 / QQ 音乐 / LyricsX 都是屏幕宽度 60-75%)。
    ///
    /// 长短边都跟着屏幕算,不写死 pt:同一组数字在 1280×800 的笔记本上会占掉
    /// 大半个屏,在 6K 显示器上又小得像贴纸。高度尤其不能固定 —— 歌词字号本身
    /// 是按长边算的 (长边 6%,上限 64pt),所以面板高度按"字号能排下双行 + 顶部
    /// 工具栏"推出来,超宽屏上就不会剩一大片空白。
    private static var horizontalSize: NSSize {
        let visible = referenceScreen
        // 宽度下限 720pt:顶部工具栏五颗按钮加内边距约 160pt,720 给长歌词留够余量。
        let width = min(max(visible.width * 0.62, 720), 1600)
        let fontSize = min(64, max(20, width * 0.06))
        // 双行 (当前行 + 提示行 ≈ 1.55 倍字号) + 行距 + 上下留白 ≈ 2.4 倍字号,
        // 再加顶部工具栏那条。最后夹到可见高度的 30% 以内。
        let height = min(max(fontSize * 2.4 + Self.toolbarAllowance, 150), visible.height * 0.3)
        return NSSize(width: width, height: height)
    }

    /// 纵向布局默认尺寸 —— 跟横向尺寸"长宽对调",但 height 还要再
    /// clamp 到屏可见区域的 85% 以内,免得长条延伸到屏幕外把底部按钮
    /// 顶到 dock 下面点不到。屏幕短的笔记本 (13/14 寸 1080p) 上长边可
    /// 能缩到 ~700pt,这是预期的。
    private static var verticalSize: NSSize {
        let h = horizontalSize
        let maxAllowed = referenceScreen.height * 0.85
        return NSSize(width: max(h.height, 240), height: min(h.width, maxAllowed))
    }

    /// 顶部悬浮工具栏占掉的高度,跟 DesktopLyricsView.topToolbarHeight 对齐。
    private static let toolbarAllowance: CGFloat = 38

    init() {
        let visibility = MacLyricsVisibilityPreferences.restore()
        if visibility.desktop { show(notifyUser: false) }
        if visibility.island { island.show() }
        // 不挂主队列: 写 UserDefaults 的线程会同步等主队列上的回调跑完 (#200)。
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshInteractionPreferences()
            }
        }
    }

    deinit {
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
        for monitor in pointerMonitors { NSEvent.removeMonitor(monitor) }
        pointerTimer?.invalidate()
    }

    func toggle() {
        if isShowing { hide(notifyUser: true) } else { show(notifyUser: true) }
    }

    private var isShowing: Bool {
        panel?.isVisible == true
    }

    func show(notifyUser: Bool = true) {
        MacLyricsVisibilityPreferences.setDesktopVisible(true)
        showFloatingPanel()
        if notifyUser {
            presentVisibilityFeedback(shown: true)
        }
    }

    func hide(notifyUser: Bool = true) {
        let wasShowing = isShowing
        MacLyricsVisibilityPreferences.setDesktopVisible(false)
        if let saved = playbackBarReturn {
            playbackBarReturn = nil
            playbackBarWindow = nil
            panel?.setFrame(saved.frame, display: false)
            MacPlaybackBarPlacement.shared.desktopLyricsDidClose()
        }
        dismissFloatingPanel()
        if notifyUser && wasShowing {
            presentVisibilityFeedback(shown: false)
        }
    }

    private func dismissFloatingPanel() {
        dragAnchor = nil
        stopPointerTracking()
        DesktopLyricsInteraction.shared.contentRect = .null
        panel?.orderOut(nil)
        panel?.contentView = nil
        hostingController = nil
    }

    func detachPlaybackBar(from window: NSWindow, at point: NSPoint?) {
        let wasShowing = isShowing
        playbackBarWindow = window
        showFloatingPanel { panel in
            playbackBarReturn = (panel.frame, wasShowing)
            if let point, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) }) {
                let frame = MacPlaybackBarDrop.screenFrame(size: panel.frame.size, at: point, in: screen.visibleFrame)
                panel.setFrame(frame, display: false)
            }
        }
    }

    func reattachPlaybackBar() {
        guard let saved = playbackBarReturn else { return }
        playbackBarReturn = nil
        playbackBarWindow = nil
        if !saved.wasShowing { dismissFloatingPanel() }
        panel?.setFrame(saved.frame, display: saved.wasShowing)
        if let panel { moveOnScreenIfNeeded(panel) }
    }

    private func presentVisibilityFeedback(shown: Bool) {
        let key = "desktopLyrics.visibility"
        guard shown else {
            PMToastPresenter.shared.show(
                PMToastItem(
                    key: key,
                    message: String(localized: "desktop_lyrics_hidden"),
                    systemImage: "captions.bubble"
                )
            )
            return
        }
        let services = AppServices.shared
        let player = services.playerService
        guard let song = player.currentSong, !player.isLiveRadio else {
            PMToastPresenter.shared.show(
                PMToastItem(
                    key: key,
                    message: String(localized: "desktop_lyrics_shown"),
                    systemImage: "captions.bubble.fill"
                )
            )
            return
        }
        let sourceManager = services.sourceManager
        let sourceType = services.sourcesStore.source(id: song.sourceID)?.type
        Task { @MainActor in
            let loaded = await LyricsLoader.loadForDisplay(
                for: song,
                sourceManager: sourceManager,
                sourceType: sourceType
            )
            guard self.isShowing else { return }
            // 等歌词的这段时间里可能已经换了歌(或换成电台):「这首没有歌词」只对还在放的那一首说。
            let lacksLyrics = loaded.isEmpty && player.currentSong?.id == song.id && !player.isLiveRadio
            PMToastPresenter.shared.show(
                PMToastItem(
                    key: key,
                    message: String(localized: lacksLyrics ? "desktop_lyrics_shown_no_lyrics" : "desktop_lyrics_shown"),
                    systemImage: "captions.bubble.fill"
                )
            )
        }
    }

    func setIslandVisible(_ enabled: Bool) {
        MacLyricsVisibilityPreferences.setIslandVisible(enabled)
        if enabled {
            if !island.isShowing {
                island.show(preferring: panel?.isVisible == true ? panel?.screen : nil)
            }
        } else {
            island.dismiss()
        }
    }

    private func showFloatingPanel(prepare: (NSPanel) -> Void = { _ in }) {
        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
        } else {
            panel = makePanel()
            self.panel = panel
        }
        if panel.contentView == nil {
            panel.contentView = makeContentView(for: panel)
        }
        prepare(panel)
        panel.alphaValue = 1
        panel.ignoresMouseEvents = clickThrough
        panel.orderFrontRegardless()
        configurePointerTracking()
    }

    /// 用户切换排版时把 panel 拉成对应朝向。围绕中心点缩放,避免
    /// 从某个角"长"出来视觉跳变。如果用户已经手动拖到接近目标尺寸
    /// (可能他自己定的),不强行覆盖。
    private func applyLayoutSize(_ layout: DesktopLyricsLayout) {
        guard let panel else { return }
        let target: NSSize
        switch layout {
        case .single, .dual: target = Self.horizontalSize
        case .vertical: target = Self.verticalSize
        }
        let current = panel.frame
        // 已经接近就不动 —— 用户可能拖过自定义尺寸,不要每次切排版
        // 都把人家辛苦调好的尺寸抹掉。
        if abs(current.width - target.width) < 60,
           abs(current.height - target.height) < 60 {
            return
        }
        let center = NSPoint(x: current.midX, y: current.midY)
        let newFrame = NSRect(
            x: center.x - target.width / 2,
            y: center.y - target.height / 2,
            width: target.width,
            height: target.height
        )
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(newFrame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(newFrame, display: true)
        }
    }

    private func refreshInteractionPreferences() {
        let locked = isLockedNow
        let enabled = UserDefaults.standard.bool(forKey: DesktopLyricsInteraction.clickThroughKey)
        guard lastKnownLocked != locked || clickThrough != enabled else { return }
        lastKnownLocked = locked
        clickThrough = enabled
        if locked { dragAnchor = nil }
        configurePointerTracking()
    }

    // MARK: - 鼠标穿透

    private func configurePointerTracking() {
        guard isShowing else { return }
        if clickThrough {
            stopPointerTracking()
        } else {
            startPointerTracking()
        }
        updatePassthrough()
    }

    private func startPointerTracking() {
        guard pointerTimer == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .scrollWheel
        ]
        // 监视器回调同步跑在主事件循环上,但 SDK 没给它标 @MainActor。
        // 回调里只读 NSEvent.mouseLocation (静态、线程安全),不碰传进来的
        // event,所以不需要像键盘监视器那样把事件装箱搬运。
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePassthrough()
            }
        }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePassthrough()
            }
            return event
        }) {
            pointerMonitors.append(local)
        }

        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePassthrough()
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func stopPointerTracking() {
        for monitor in pointerMonitors { NSEvent.removeMonitor(monitor) }
        pointerMonitors.removeAll()
        pointerTimer?.invalidate()
        pointerTimer = nil
        DesktopLyricsInteraction.shared.engaged = false
        // 面板中途被收起时松手事件到不了 SwiftUI,拖动锚点会滞留;留着它下次
        // 开拖第一帧就会按旧锚点跳一下,还会把穿透判定钉在"进入"上。
        dragAnchor = nil
    }

    /// 按指针此刻的位置决定面板吃不吃鼠标事件。
    ///
    /// 进入只认两块:量出来的歌词矩形,和右上角那个把手。跟背板开没开、锁没锁
    /// 都无关 —— 关掉背板只是不画那块玻璃,字还在原地,指针落到字上就得能浮出
    /// 工具栏;之前把"关掉背板"等同于整窗穿透,结果面板上唯一能碰的只剩一块
    /// 看不见的把手,用户再也够不到「显示背板」,也拖不动歌词。锁定同理:碰到
    /// 字要能浮出解锁提示,锁定本身只管禁掉拖动、把 chrome 换成解锁按钮。
    private func updatePassthrough() {
        guard let panel, panel.isVisible else { return }
        DesktopLyricsInteraction.shared.updateMouseHandling(for: panel, clickThrough: clickThrough) {
            pointerEngagesPanel(panel)
        }
    }

    private func pointerEngagesPanel(_ panel: NSPanel) -> Bool {
        let interaction = DesktopLyricsInteraction.shared
        let mouse = NSEvent.mouseLocation
        // 正在拖动 (锚点在、左键还按着) 或正在从边缘拉尺寸:中途绝不能切回穿透。
        // 拖动时面板比指针慢一个事件,快拖会让指针短暂落到面板外,按几何判会
        // 误判成离开,chrome 一闪、拖动也可能断掉。
        let dragging = dragAnchor != nil && NSEvent.pressedMouseButtons & 0x1 != 0
        if interaction.keepsEngaged || dragging || panel.inLiveResize {
            return true
        }
        if interaction.engaged {
            // 进入后保留整窗热区,指针才能从歌词移动到边缘工具栏。
            return panel.frame.contains(mouse)
        }
        return interactiveRectOnScreen(panel).contains(mouse)
            || cornerHandleOnScreen(panel).contains(mouse)
    }

    /// view 上报的内容矩形换算成屏幕坐标。SwiftUI 那边是左上原点、y 向下,
    /// AppKit 是左下原点、y 向上,所以要按面板高度翻一次。面板是 borderless,
    /// 窗口坐标系跟 contentView 的重合,不用再减标题栏。
    private func interactiveRectOnScreen(_ panel: NSPanel) -> NSRect {
        let rect = DesktopLyricsInteraction.shared.contentRect
        guard !rect.isNull, !rect.isEmpty else { return panel.frame }
        let flipped = NSRect(
            x: rect.minX,
            y: panel.frame.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        return panel.convertToScreen(flipped).intersection(panel.frame)
    }

    /// 面板右上角常驻的一小块把手 —— 悬浮工具栏和锁定提示本来就锚在这儿。
    /// 它是歌词矩形之外的第二个入口,纯几何算出来、不经过 SwiftUI 测量:
    /// 歌词矩形还没量到、量错了,或者字小到很难瞄准时,从这儿照样能进来
    /// 够到工具栏和解锁按钮。
    private func cornerHandleOnScreen(_ panel: NSPanel) -> NSRect {
        let frame = panel.frame
        let size = NSSize(width: min(150, frame.width), height: min(40, frame.height))
        return NSRect(
            x: frame.maxX - size.width,
            y: frame.maxY - size.height,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - 窗口拖动

    /// 桌面歌词的拖动自己做,不再交给 NSWindow.isMovableByWindowBackground ——
    /// panel 的 contentView 是 SwiftUI 的承载视图,它会把背景区域的 mouseDown
    /// 一并吃掉,AppKit 那条"点背景拖窗口"的路径就再也拿不到事件 (macOS 27 上
    /// 表现为解锁状态下歌词完全拖不动,只能待在初始位置)。改由 SwiftUI 侧识别
    /// 拖拽手势、这里直接搬 panel,行为在各版本 macOS 上都一致。
    /// 锁定时直接不动,菜单栏/悬浮锁按钮解锁后才恢复。
    private func updateWindowDrag() {
        guard let panel, !clickThrough, !isLockedNow else { return }
        // 第一帧只记锚点:锚点同时取"此刻的鼠标位置"和"此刻的窗口原点",
        // 之后的位移都相对这一刻算,所以起手不会有跳一下的偏移。
        guard let anchor = dragAnchor else {
            dragAnchor = (NSEvent.mouseLocation, panel.frame.origin)
            return
        }
        let mouse = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(
            x: anchor.origin.x + (mouse.x - anchor.mouse.x),
            y: anchor.origin.y + (mouse.y - anchor.mouse.y)
        ))
    }

    private func endWindowDrag() {
        guard dragAnchor != nil else { return }
        dragAnchor = nil
        if playbackBarReturn != nil {
            if let panel, isOverPlaybackBarDock(below: panel) {
                MacPlaybackBarPlacement.shared.set(.docked)
            }
            return
        }
        // setFrameOrigin 是代码改的 frame,不会触发 autosave 的自动落盘,
        // 松手时显式存一次,下次打开才回到用户拖好的位置。
        panel?.saveFrame(usingName: Self.frameAutosaveName)
    }

    private func isOverPlaybackBarDock(below panel: NSPanel) -> Bool {
        let pointer = NSEvent.mouseLocation
        let target = NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: panel.windowNumber)
        return [playbackBarWindow, NSApp.mainWindow].compactMap { $0 }.contains { window in
            window.windowNumber == target && window.isVisible && window.isOnActiveSpace && !window.isMiniaturized
                && MacPlaybackBarDrop.canReattach(at: pointer, in: MacPlaybackBarDrop.contentFrame(of: window))
        }
    }

    /// 存下来的 frame 可能整块落在屏幕外 (拔掉外接屏、换分辨率、显示器重新排列),
    /// 那样窗口就"打开了但看不见"。只要和任何一块屏的可见区域都不相交就挪回主屏。
    private func moveOnScreenIfNeeded(_ panel: NSPanel) {
        let frame = panel.frame
        guard !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return }
        applyDefaultOrigin(panel)
    }

    /// 默认位置:横向居中、贴 Dock 上方。
    ///
    /// 面板底边只留 `defaultDockClearance` 这么点缝 —— 歌词正文在面板里居中于
    /// 工具栏下方,面板自己又有 16pt 底部留白,所以字离 Dock 顶实际还有四五十 pt。
    /// 之前留 80pt,再叠上面板内的留白,1080p 屏上字浮在离底边近四分之一屏的
    /// 地方,用户反馈「默认位置偏高」(#156);同类桌面歌词 (网易云 / QQ 音乐 /
    /// LyricsX) 默认都是贴着 Dock 上沿放。
    private static let defaultDockClearance: CGFloat = 24

    private func applyDefaultOrigin(_ panel: NSPanel) {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let frame = panel.frame
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - frame.width / 2,
            y: visible.minY + Self.defaultDockClearance
        ))
    }

    static func makeFloatingPanel(initialSize: NSSize) -> NSPanel {
        // .resizable + .borderless 让 panel 没有标题条但仍可从四边
        // 拖拽改尺寸。SwiftUI 内部 GeometryReader 会按新尺寸刷新字号。
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 80, width: initialSize.width, height: initialSize.height),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.title = String(localized: "desktop_lyrics_title")
        panel.level = .floating
        // 拖动改由 updateWindowDrag 负责,这里保持关闭:
        // 两条路径同时生效会把同一次拖动算两遍,窗口跑得比鼠标快一倍。
        panel.isMovableByWindowBackground = false
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 90, height: 70)
        // 让本地监视器在指针压在面板自己头上时也能收到移动事件 —— 面板不
        // 穿透的那段时间就靠它保持同步。
        panel.acceptsMouseMovedEvents = true
        return panel
    }

    private func makePanel() -> NSPanel {
        let panel = Self.makeFloatingPanel(initialSize: Self.horizontalSize)
        panel.setFrameAutosaveName(Self.frameAutosaveName)
        // setFrameAutosaveName 只登记"以后自动存",不会把上次存的 frame 读回来
        // (读是 setFrameUsingName 的事)。少了这一步,每次开桌面歌词都回到
        // contentRect 给的 (0, 80) —— 也就是屏幕左下角偏上一点点,用户上次
        // 拖到哪全白费。
        if panel.setFrameUsingName(Self.frameAutosaveName) {
            moveOnScreenIfNeeded(panel)
        } else {
            applyDefaultOrigin(panel)
        }

        panel.contentView = makeContentView(for: panel)
        return panel
    }

    private func makeContentView(for panel: NSPanel) -> NSView {
        let host = NSHostingController(
            rootView: DesktopLyricsView(
                onClose: { [weak self] in self?.hide() },
                onLayoutChange: { [weak self] layout in
                    self?.applyLayoutSize(layout)
                },
                onWindowDragChanged: { [weak self] in self?.updateWindowDrag() },
                onWindowDragEnded: { [weak self] in self?.endWindowDrag() },
                onContentRectChange: { [weak self] rect in
                    DesktopLyricsInteraction.shared.contentRect = rect
                    // 换歌、切排版都会改这块矩形。指针没动时监视器不会响,
                    // 这里顺手重算一次,免得热区跟着歌词变了状态还是旧的。
                    self?.updatePassthrough()
                },
                onEnterIsland: { [weak self] in self?.setIslandVisible(true) }
            ).applyPrimuseEnvironments()
        )
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.frame = NSRect(origin: .zero, size: panel.contentRect(forFrameRect: panel.frame).size)
        host.view.autoresizingMask = [.width, .height]
        hostingController = host
        return host.view
    }
}

enum MacPlaybackBarMode: Int {
    case docked, floating, desktopLyrics, hidden

    var isInWindow: Bool { self == .docked || self == .floating }
    var windowInset: CGFloat { self == .floating ? 10 : 0 }

    var menuTitle: String {
        switch self {
        case .docked: String(localized: "playback_bar_dock")
        case .floating: String(localized: "playback_bar_float")
        case .desktopLyrics: String(localized: "desktop_lyrics_title")
        case .hidden: String(localized: "playback_bar_hide")
        }
    }
}

enum MacPlaybackBarDrop {
    struct Preview: Equatable {
        let mode: MacPlaybackBarMode
        let bottomInset: CGFloat
    }

    static func preview(
        at point: CGPoint,
        from start: CGPoint,
        mode: MacPlaybackBarMode,
        window: CGRect,
        screens: [CGRect]
    ) -> Preview {
        let depth = mode.windowInset + point.y - start.y
        let dragInset = min(max(depth, 0), max(window.height - PMSize.bottomBar - 12, 0))
        if !window.insetBy(dx: -18, dy: -18).contains(point),
           screens.contains(where: { $0.contains(point) }) {
            return Preview(mode: .desktopLyrics, bottomInset: dragInset)
        }
        let snapDepth: CGFloat = mode == .floating ? 6 : 18
        if depth <= snapDepth { return Preview(mode: .docked, bottomInset: 0) }
        return Preview(mode: .floating, bottomInset: dragInset)
    }

    static func canReattach(at point: CGPoint, in window: CGRect) -> Bool {
        window.contains(point) && point.y <= window.minY + PMSize.bottomBar
    }

    static func screenFrame(size: CGSize, at point: CGPoint, in screen: CGRect) -> CGRect {
        let width = min(size.width, screen.width)
        let height = min(size.height, screen.height)
        return CGRect(
            x: min(max(point.x - width / 2, screen.minX), screen.maxX - width),
            y: min(max(point.y - height / 2, screen.minY), screen.maxY - height),
            width: width,
            height: height
        )
    }

    @MainActor static func contentFrame(of window: NSWindow) -> CGRect {
        guard let content = window.contentView else { return window.frame }
        return window.convertToScreen(content.convert(content.bounds, to: nil))
    }
}

@MainActor
@Observable
final class MacPlaybackBarPlacement {
    private(set) var mode = MacPlaybackBarMode.docked
    @ObservationIgnored private weak var desktopLyrics: DesktopLyricsWindowController?
}

extension MacPlaybackBarPlacement {
    static let shared = MacPlaybackBarPlacement()

    func set(_ newMode: MacPlaybackBarMode, from window: NSWindow? = nil, at point: NSPoint? = nil) {
        guard newMode != mode else { return }
        if newMode == .desktopLyrics {
            guard let window, let controller = PrimuseAppDelegate.shared?.desktopLyrics else { return }
            desktopLyrics = controller
            controller.detachPlaybackBar(from: window, at: point)
        } else if mode == .desktopLyrics {
            desktopLyrics?.reattachPlaybackBar()
            desktopLyrics = nil
        }
        pmWithAnimation(.panel) { mode = newMode }
    }

    func desktopLyricsDidClose() {
        guard mode == .desktopLyrics else { return }
        desktopLyrics = nil
        pmWithAnimation(.panel) { mode = .docked }
    }
}

final class MacPlaybackBarDragHandleView: NSView {
    var onPreview: (MacPlaybackBarDrop.Preview?) -> Void = { _ in }
    private var start: (point: CGPoint, mode: MacPlaybackBarMode)?
    private var didDrag = false
    private var previewPanel: NSPanel?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let title = String(localized: "playback_bar_position")
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        window.makeFirstResponder(self)
        start = (window.convertPoint(toScreen: event.locationInWindow), MacPlaybackBarPlacement.shared.mode)
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let start else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        guard didDrag || hypot(point.x - start.point.x, point.y - start.point.y) >= 5 else { return }
        didDrag = true
        let preview = drop(at: point, from: start, in: window)
        onPreview(preview)
        updatePreviewPanel(at: preview.mode == .desktopLyrics ? point : nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, let start else { return }
        let dragged = didDrag
        let point = window.convertPoint(toScreen: event.locationInWindow)
        cancelDrag()
        if dragged {
            MacPlaybackBarPlacement.shared.set(drop(at: point, from: start, in: window).mode, from: window, at: point)
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            showMenu()
        }
    }

    func handlesDragCancellation(_ event: NSEvent) -> Bool {
        start != nil && event.keyCode == 53
            && event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }

    override func keyDown(with event: NSEvent) {
        guard handlesDragCancellation(event) else {
            super.keyDown(with: event)
            return
        }
        cancelDrag()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            start = nil
            previewPanel?.orderOut(nil)
            previewPanel = nil
        }
    }

    override func accessibilityPerformPress() -> Bool {
        showMenu()
        return true
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        cancelDrag()
    }

    private func cancelDrag() {
        guard start != nil else { return }
        start = nil
        didDrag = false
        previewPanel?.orderOut(nil)
        previewPanel = nil
        onPreview(nil)
    }

    private func drop(at point: CGPoint, from start: (point: CGPoint, mode: MacPlaybackBarMode), in window: NSWindow)
        -> MacPlaybackBarDrop.Preview {
        MacPlaybackBarDrop.preview(
            at: point, from: start.point, mode: start.mode,
            window: MacPlaybackBarDrop.contentFrame(of: window), screens: NSScreen.screens.map(\.visibleFrame)
        )
    }

    private func showMenu() {
        let menu = NSMenu()
        let current = MacPlaybackBarPlacement.shared.mode
        for mode in [MacPlaybackBarMode.docked, .floating, .desktopLyrics, .hidden] {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.state = current == mode ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
    }

    @objc private func selectMode(_ item: NSMenuItem) {
        guard let mode = MacPlaybackBarMode(rawValue: item.tag) else { return }
        MacPlaybackBarPlacement.shared.set(mode, from: window)
    }

    private func updatePreviewPanel(at point: CGPoint?) {
        guard let point, let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) }) else {
            previewPanel?.orderOut(nil)
            return
        }
        let frame = MacPlaybackBarDrop.screenFrame(size: CGSize(width: 190, height: 44), at: point, in: screen.visibleFrame)
        if let previewPanel {
            previewPanel.setFrame(frame, display: true)
            if !previewPanel.isVisible { previewPanel.orderFrontRegardless() }
            return
        }
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView:
            Label("desktop_lyrics_title", systemImage: "captions.bubble.fill")
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: Capsule())
        )
        previewPanel = panel
        panel.orderFrontRegardless()
    }
}
#endif
