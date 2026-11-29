#if DEBUG && os(macOS)
import AppKit
import ApplicationServices
import PrimuseKit

/// 在进程内按脚本执行辅助功能动作，给编译机上无人值守地复测界面用。
///
/// 编译机屏幕常年锁着，外部辅助功能客户端这时只看得到菜单栏、看不到窗口内容，
/// 所以动作只能从进程里发：先以客户端身份问自己一次，让 SwiftUI 把辅助功能树建出来，
/// 再遍历窗口的辅助功能元素，在主线程运行循环上直接调用它们的动作 —— 与 AppKit
/// 收到外部请求后的派发方式相同，不在任何视图更新里。
///
/// `PRIMUSE_DEBUG_AX_SCRIPT="wait:8;scrollend;wait:2;report"`，步骤用分号隔开：
/// - `wait:<秒>`：等待。
/// - `playlist:<歌单名>`：等曲库装好，把全部音乐建成（或沿用）这个名字的歌单，
///   并把 Mac 主窗口下次启动恢复的页面设成它。
/// - `openplaylist:<歌单名>`：同上，再把主窗口当场换到这张歌单 —— 量大歌单页的构造开销用。
/// - `scrollend` / `scrolltop`：对所有暴露 `AXScrollToBottom` / `AXScrollToTop` 的元素执行该动作。
/// - `report`：记下窗口里每个滚动视图的位置与文档尺寸。
/// - `window:<宽>x<高>`：把主窗口改成这个尺寸（点）。
/// - `resize:<宽1>-<宽2>x<高>:<步数>`：主窗口从宽1 一步步改到宽2 再改回来，每步同步排版、画一帧，
///   隔 16 毫秒再走下一步；记下每步同步耗时和这 16 毫秒被拖了多久（异步跟进的排版也算在里面）——
///   量拖动缩放窗口顺不顺用。
/// - `scroll:<y>`：把主窗口里最大的那个竖向滚动视图滚到 y。
/// - `route:<页面>`：主窗口换到这一页，写法同 `primuse.navigation.macRoute.v1`（home、section:albums…）。
/// - `open:album:<片段>` / `open:artist:<片段>` / `open:book:<片段>`：把名字含这一段（不分大小写）的第一张专辑、
///   第一位艺人、第一本有声书压进当前页的详情栈，和在页面里点进去走同一条通知。
/// - `snapshot:<png 路径>`：把主窗口内容离屏画成 PNG —— 锁屏时 screencapture 只拍得到壁纸。
/// - `click:<x>,<y>`：在主窗口内容里这一点（点，从左上角量）按一下鼠标左键，事件走窗口正常的派发 ——
///   核对点按面（`PMScrollingButton`）和系统按钮点下去是不是同一个结果。
/// - `axbuttons`：数主窗口辅助功能树里角色是按钮的元素、带「按下」动作的元素，并逐个记下按钮的标签，
///   核对换成点按面后旁白看到的按钮没少。
/// - `layers`：按类名统计主窗口的图层树，系统私有类（背板、传送门、远端图层）逐个记下位置 ——
///   离屏截图某块画不出来时拿它找原因。
/// - `trace:<标签>`：开始 1.5 秒的红绿灯状态取样（`PMWindowChromeTrace`），换页前先开好能看到换页前的样子。
/// - `tool:<MacTool 原始值>`：打开这个工具弹框（cacheSync、deviceTransfer…），和菜单栏「工具」走同一条通知。
/// - `press:<辅助功能标识>`：在所有窗口的辅助功能树里找标识是这个的元素，执行「按下」——
///   打开页头按钮挂的弹框、弹出层用。
/// - `present:<页面>`：弹出 `PRIMUSE_DEBUG_PRESENT` 认得的那个页面（先收起正在弹的）；`present:` 不带页面就是收起。
/// - `windows:<png 路径前缀>`：把主窗口以外看得见的窗口（弹框、弹出层）各画一张 PNG，
///   文件名后缀是序号和窗口类名 —— `snapshot:` 只拍主窗口，弹框是单独的窗口。
/// - `quit`：退出 App。
/// 每一步都写 🧪 日志。
enum DebugAccessibilityScript {
    @MainActor
    static func runIfRequested() {
        guard let script = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_AX_SCRIPT"],
              !script.isEmpty else { return }
        let steps = script.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        plog("🧪 AX script: \(steps)")
        Task { @MainActor in
            for step in steps {
                await run(step)
            }
            plog("🧪 AX script: done")
        }
    }

    @MainActor
    private static func run(_ step: String) async {
        let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "wait":
            try? await Task.sleep(for: .seconds(Double(argument) ?? 1))
        case "playlist":
            await preparePlaylist(named: argument)
        case "openplaylist":
            let id = await preparePlaylist(named: argument)
            NotificationCenter.default.post(name: .primuseDebugSelectRoute, object: "playlist:\(id)")
        case "scrollend":
            await perform("AXScrollToBottom")
        case "scrolltop":
            await perform("AXScrollToTop")
        case "report":
            report()
        case "window":
            resizeMainWindow(argument)
        case "resize":
            await sweepMainWindowWidth(argument)
        case "scroll":
            scrollMainWindow(to: Double(argument) ?? 0)
        case "route":
            NotificationCenter.default.post(name: .primuseDebugSelectRoute, object: argument)
            plog("🧪 AX script: route -> \(argument)")
        case "open":
            openDetail(argument)
        case "snapshot":
            snapshotMainWindow(to: argument)
        case "click":
            click(argument)
        case "axbuttons":
            await countButtons()
        case "layers":
            reportLayers()
        case "trace":
            PMWindowChromeTrace.start(argument)
        case "tool":
            NotificationCenter.default.post(name: .primuseOpenMacTool, object: argument)
            plog("🧪 AX script: tool -> \(argument)")
        case "press":
            await press(identifier: argument)
        case "present":
            NotificationCenter.default.post(name: .primuseDebugPresentPage, object: argument)
            plog("🧪 AX script: present -> \(argument)")
        case "windows":
            snapshotAuxiliaryWindows(prefix: argument)
        case "quit":
            NSApp.terminate(nil)
            // 开着弹框时系统会拒绝退出, 等一下还在就直接结束进程。
            try? await Task.sleep(for: .seconds(3))
            exit(0)
        default:
            plog("🧪 AX script: unknown step \(step)")
        }
    }

    @MainActor
    @discardableResult
    private static func preparePlaylist(named name: String) async -> String {
        let library = AppServices.shared.musicLibrary
        for _ in 0..<120 where !library.isUsable || library.catalogMusicSongCount() == 0 {
            try? await Task.sleep(for: .seconds(1))
        }
        let songIDs = library.catalogScopedSongs(.visibleMusic).map(\.id)
        let playlist = library.playlists.first(where: { $0.name == name })
            ?? library.createPlaylist(name: name, songIDs: songIDs)
        UserDefaults.standard.set("playlist:\(playlist.id)", forKey: "primuse.navigation.macRoute.v1")
        plog("🧪 AX script: playlist '\(name)' id=\(playlist.id) songs=\(library.playlistSongs(playlist.id).count)")
        return playlist.id
    }

    @MainActor
    private static func openDetail(_ argument: String) {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            plog("🧪 AX script: open \(argument) skipped")
            return
        }
        let needle = parts[1].lowercased()
        let library = AppServices.shared.musicLibrary
        switch parts[0] {
        case "album":
            guard let album = library.catalogAlbums().first(where: { $0.title.lowercased().contains(needle) }) else { break }
            NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
            plog("🧪 AX script: open album '\(album.title)'")
            return
        case "artist":
            guard let artist = library.catalogArtists().first(where: { $0.name.lowercased().contains(needle) }) else { break }
            NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
            plog("🧪 AX script: open artist '\(artist.name)'")
            return
        case "book":
            let store = SpokenWordStore.shared
            let items = library.catalogSpokenWordSongs().map { SpokenWordBookSupport.item(for: $0, store: store) }
            guard let book = SpokenWordBookGrouping.books(from: items)
                .first(where: { $0.title.lowercased().contains(needle) }) else { break }
            NotificationCenter.default.post(name: .primuseDetailOpenSpokenWordBook, object: book.id)
            plog("🧪 AX script: open book '\(book.title)'")
            return
        default:
            break
        }
        plog("🧪 AX script: open \(argument) found nothing")
    }

    @MainActor
    private static func perform(_ action: String) async {
        await connectAccessibilityClient()
        var targets: [NSObject] = []
        for window in NSApp.windows where window.isVisible {
            collect(window, action: action, depth: 0, into: &targets)
        }
        plog("🧪 AX script: \(targets.count) element(s) expose \(action)")
        let selector = NSSelectorFromString("accessibilityPerformAction:")
        for target in targets {
            typealias PerformAction = @convention(c) (NSObject, Selector, NSString) -> Bool
            let handled = unsafeBitCast(target.method(for: selector), to: PerformAction.self)(target, selector, action as NSString)
            plog("🧪 AX script: \(action) on \(type(of: target)) returned \(handled)")
        }
    }

    /// SwiftUI 只在有辅助功能客户端连上后才建辅助功能树。从后台线程以客户端身份把自己的窗口
    /// 走一遍（主线程这时空着，能应答），树就建好了。
    @MainActor
    private static func connectAccessibilityClient() async {
        let pid = getpid()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                let application = AXUIElementCreateApplication(pid)
                var windows: CFTypeRef?
                AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows)
                for window in (windows as? [AXUIElement]) ?? [] {
                    touch(window, depth: 0)
                }
                continuation.resume()
            }
        }
        try? await Task.sleep(for: .milliseconds(500))
    }

    private static func touch(_ element: AXUIElement, depth: Int) {
        guard depth < 24 else { return }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        for child in (children as? [AXUIElement]) ?? [] {
            touch(child, depth: depth + 1)
        }
    }

    @MainActor
    private static func collect(_ element: Any, action: String, depth: Int, into targets: inout [NSObject]) {
        guard depth < 48, let object = element as? NSObject else { return }
        if let names = send("accessibilityActionNames", to: object) as? [String], names.contains(action) {
            targets.append(object)
        }
        for child in (send("accessibilityChildren", to: object) as? [Any]) ?? [] {
            collect(child, action: action, depth: depth + 1, into: &targets)
        }
    }

    /// SwiftUI 的辅助功能节点不声明遵循 `NSAccessibilityProtocol`，只能按选择子问。
    private static func send(_ selectorName: String, to object: NSObject) -> Any? {
        let selector = NSSelectorFromString(selectorName)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    @MainActor
    private static func click(_ argument: String) {
        let values = argument.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard values.count == 2, let window = mainWindow, let content = window.contentView else {
            plog("🧪 AX script: click \(argument) skipped")
            return
        }
        let local = NSPoint(x: values[0], y: content.isFlipped ? values[1] : content.bounds.height - values[1])
        let location = content.convert(local, to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            )
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
        // 窗口不是关键窗口时第一下只用来激活窗口, 点不到内容; 先把它变成关键窗口。
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // 抬起先排进队列: 按下若进了控件自己的跟踪循环, 它从队列里取得到抬起, 不会一直等。
        NSApp.postEvent(up, atStart: false)
        window.sendEvent(down)
        plog("🧪 AX script: click \(values[0]),\(values[1]) -> window \(location) key=\(window.isKeyWindow) hit=\(content.hitTest(location).map { String(describing: type(of: $0)) } ?? "nil")")
    }

    @MainActor
    private static func countButtons() async {
        await connectAccessibilityClient()
        guard let window = mainWindow else { return }
        var buttons: [String] = []
        var pressable = 0
        countButtons(in: window, depth: 0, buttons: &buttons, pressable: &pressable)
        plog("🧪 AX script: axbuttons role=\(buttons.count) press=\(pressable)")
        for label in buttons.sorted() {
            plog("🧪 AX script: axbutton \(label)")
        }
    }

    @MainActor
    private static func countButtons(in element: Any, depth: Int, buttons: inout [String], pressable: inout Int) {
        guard depth < 48, let object = element as? NSObject else { return }
        if (send("accessibilityRole", to: object) as? String) == NSAccessibility.Role.button.rawValue {
            let label = (send("accessibilityLabel", to: object) as? String)
                ?? (send("accessibilityTitle", to: object) as? String)
                ?? ""
            buttons.append(label.isEmpty ? "(no label)" : String(label.prefix(60)))
        }
        if let names = send("accessibilityActionNames", to: object) as? [String],
           names.contains(NSAccessibility.Action.press.rawValue) {
            pressable += 1
        }
        for child in (send("accessibilityChildren", to: object) as? [Any]) ?? [] {
            countButtons(in: child, depth: depth + 1, buttons: &buttons, pressable: &pressable)
        }
    }

    @MainActor
    private static func report() {
        for window in NSApp.windows where window.isVisible {
            guard let content = window.contentView else { continue }
            for scrollView in scrollViews(in: content) {
                guard let document = scrollView.documentView else { continue }
                let visible = scrollView.contentView.bounds
                let end = scrollView.contentView.constrainBoundsRect(
                    NSRect(origin: NSPoint(x: 1e7, y: document.isFlipped ? 1e7 : -1e7), size: visible.size)
                ).origin
                plog("🧪 AX script: scroll view \(type(of: scrollView)) origin=\(visible.origin) visible=\(visible.size) document=\(document.frame.size) end=\(end)")
            }
        }
    }

    @MainActor
    private static var mainWindow: NSWindow? {
        NSApp.windows
            .filter { $0.isVisible && $0.styleMask.contains(.titled) }
            .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    @MainActor
    private static func resizeMainWindow(_ argument: String) {
        let size = argument.split(separator: "x").compactMap { Double($0) }
        guard size.count == 2, let window = mainWindow else {
            plog("🧪 AX script: window \(argument) skipped")
            return
        }
        var frame = window.frame
        frame.size = NSSize(width: size[0], height: size[1])
        window.setFrame(frame, display: true)
        plog("🧪 AX script: window -> \(window.frame.size)")
    }

    @MainActor
    private static func sweepMainWindowWidth(_ argument: String) async {
        let parts = argument.split(separator: ":").map(String.init)
        let size = (parts.first ?? "").split(separator: "x").map(String.init)
        let widths = (size.first ?? "").split(separator: "-").compactMap { Double($0) }
        let steps = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        guard widths.count == 2, size.count == 2, let height = Double(size[1]), steps > 0,
              let window = mainWindow else {
            plog("🧪 AX script: resize \(argument) skipped")
            return
        }
        let forward = (0...steps).map { widths[0] + (widths[1] - widths[0]) * Double($0) / Double(steps) }
        var syncMilliseconds: [Double] = []
        var lateMilliseconds: [Double] = []
        let clock = ContinuousClock()
        for width in forward + forward.reversed() {
            var frame = window.frame
            frame.size = NSSize(width: width, height: height)
            let start = clock.now
            window.setFrame(frame, display: true)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let synced = clock.now
            try? await Task.sleep(for: .milliseconds(16))
            syncMilliseconds.append(milliseconds(start.duration(to: synced)))
            lateMilliseconds.append(max(0, milliseconds(synced.duration(to: clock.now)) - 16))
        }
        plog("🧪 AX script: resize \(argument) steps=\(syncMilliseconds.count) "
            + "sync \(distribution(syncMilliseconds)) late \(distribution(lateMilliseconds)) "
            + "final=\(window.frame.size)")
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    /// 「中位数/p90/最大值/合计」，毫秒。
    private static func distribution(_ values: [Double]) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "-" }
        func at(_ fraction: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))] }
        return String(
            format: "p50=%.1f p90=%.1f max=%.1f sum=%.0f",
            at(0.5), at(0.9), sorted[sorted.count - 1], sorted.reduce(0, +)
        )
    }

    @MainActor
    private static func scrollMainWindow(to y: Double) {
        guard let content = mainWindow?.contentView,
              let scrollView = scrollViews(in: content)
                .filter({ ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let document = scrollView.documentView else {
            plog("🧪 AX script: scroll found no vertical scroll view")
            return
        }
        let maxY = max(0, document.frame.height - scrollView.contentView.bounds.height)
        let target = min(max(0, y), maxY)
        scrollView.contentView.scroll(to: NSPoint(
            x: scrollView.contentView.bounds.origin.x,
            y: document.isFlipped ? target : maxY - target
        ))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        plog("🧪 AX script: scroll -> \(target) of \(maxY)")
    }

    @MainActor
    private static func snapshotMainWindow(to path: String) {
        for window in NSApp.windows where window.isVisible {
            plog("🧪 AX script: window \(type(of: window)) '\(window.title)' frame=\(window.frame) key=\(window.isKeyWindow)")
        }
        guard let view = mainWindow?.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            plog("🧪 AX script: snapshot found no window")
            return
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        do {
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            plog("🧪 AX script: snapshot \(view.bounds.size) -> \(path)")
        } catch {
            plog("🧪 AX script: snapshot failed \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func press(identifier: String) async {
        await connectAccessibilityClient()
        var match: NSObject?
        func find(_ element: Any, depth: Int) {
            guard match == nil, depth < 48, let object = element as? NSObject else { return }
            if (send("accessibilityIdentifier", to: object) as? String) == identifier {
                match = object
                return
            }
            for child in (send("accessibilityChildren", to: object) as? [Any]) ?? [] {
                find(child, depth: depth + 1)
            }
        }
        for window in NSApp.windows where window.isVisible {
            find(window, depth: 0)
        }
        guard let match else {
            plog("🧪 AX script: press \(identifier) found nothing")
            return
        }
        // SwiftUI 的按钮节点认 `accessibilityPerformPress`; 不认时再按动作名发一次。
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        typealias Perform = @convention(c) (NSObject, Selector) -> Bool
        var handled = match.responds(to: pressSelector)
            && unsafeBitCast(match.method(for: pressSelector), to: Perform.self)(match, pressSelector)
        let actionSelector = NSSelectorFromString("accessibilityPerformAction:")
        typealias PerformAction = @convention(c) (NSObject, Selector, NSString) -> Bool
        if !handled, match.responds(to: actionSelector) {
            handled = unsafeBitCast(match.method(for: actionSelector), to: PerformAction.self)(
                match, actionSelector, NSAccessibility.Action.press.rawValue as NSString
            )
        }
        plog("🧪 AX script: press \(identifier) on \(type(of: match)) returned \(handled)")
    }

    @MainActor
    private static func snapshotAuxiliaryWindows(prefix: String) {
        let main = mainWindow
        var index = 0
        for window in NSApp.windows where window.isVisible && window !== main {
            // 弹出层的材质底画在内容视图外面的边框视图上, 连它一起拍。
            guard let view = window.contentView?.superview ?? window.contentView,
                  view.bounds.width > 40, view.bounds.height > 40,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let path = "\(prefix)-\(index)-\(type(of: window)).png"
            index += 1
            do {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                plog("🧪 AX script: window snapshot \(type(of: window)) \(view.bounds.size) -> \(path)")
            } catch {
                plog("🧪 AX script: window snapshot failed \(error.localizedDescription)")
            }
        }
        if index == 0 { plog("🧪 AX script: windows found no auxiliary window") }
    }

    @MainActor
    private static func reportLayers() {
        guard let root = mainWindow?.contentView?.layer else {
            plog("🧪 AX script: layers found no layer-backed window")
            return
        }
        var counts: [String: Int] = [:]
        var notable: [String] = []
        func walk(_ layer: CALayer, depth: Int) {
            let name = String(describing: type(of: layer))
            counts[name, default: 0] += 1
            // 背板、传送门、SDF(玻璃)、RenderBox 表面、远端图层这几类 renderInContext 画不出来。
            let offscreenOpaque = ["Backdrop", "Portal", "SDF", "RB", "Host", "Chameleon"]
                .contains { name.contains($0) }
            if offscreenOpaque, notable.count < 40 {
                let frame = layer.convert(layer.bounds, to: root)
                notable.append("\(name) depth=\(depth) frame=\(frame.integral) hidden=\(layer.isHidden) opacity=\(layer.opacity) filters=\(layer.filters?.count ?? 0)")
            }
            guard depth < 80 else { return }
            for sublayer in layer.sublayers ?? [] { walk(sublayer, depth: depth + 1) }
        }
        walk(root, depth: 0)
        plog("🧪 AX script: layers \(counts.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))")
        for line in notable { plog("🧪 AX script: layer \(line)") }
    }

    @MainActor
    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scrollView = view as? NSScrollView, scrollView.documentView != nil {
            found.append(scrollView)
        }
        for subview in view.subviews {
            found += scrollViews(in: subview)
        }
        return found
    }
}

extension Notification.Name {
    /// 调试脚本让主窗口换页，object 是页面的持久化写法。
    static let primuseDebugSelectRoute = Notification.Name("primuse.debug.selectRoute")
}
#endif
