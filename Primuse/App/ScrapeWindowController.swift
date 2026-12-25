#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// 把刮削元数据 sheet 改成独立 NSWindow 弹出 —— 走 macOS 标准 titled +
/// closable + resizable 窗口,用户能看到左上角红绿灯那一组系统原生窗
/// 口控件 (关闭/最小化/缩放),跟 macOS 26 设置/检查器面板风格一致。
///
/// 单例 + reuse window:每次 show() 重建 NSHostingController 让 SwiftUI
/// 状态从干净的 options 级开始,避免用户开第二次 sheet 仍停在上次的
/// preview 级。
@MainActor
final class ScrapeWindowController: NSObject, NSWindowDelegate {
    static let shared = ScrapeWindowController()
    /// v3:v2 时窗口会被内容的理想尺寸缩小并记住(见 `install`),换个名字丢掉那些记住的小尺寸。
    static let frameAutosaveName = "PrimuseScrapeOptions.v3"
    /// 内容区最小尺寸:再小结果页的封面、歌词卡片和底部按钮就放不下。
    static let minimumContentSize = NSSize(width: 680, height: 600)

    static func defaultContentSize(for visibleSize: NSSize) -> NSSize {
        NSSize(
            width: min(960, max(minimumContentSize.width, (visibleSize.width * 0.75).rounded())),
            height: min(
                visibleSize.height,
                min(920, max(minimumContentSize.height, (visibleSize.height * 0.9).rounded()))
            )
        )
    }

    /// 窗口内容区比最小尺寸还小(以前记住的小窗口、内容把窗口缩小了)时该换回的尺寸;够大时为 nil。
    static func contentSizeToRestore(current: NSSize, defaultSize: NSSize) -> NSSize? {
        current.width < minimumContentSize.width || current.height < minimumContentSize.height ? defaultSize : nil
    }

    /// 把刮削页装进窗口,窗口保持原来的位置和大小。
    ///
    /// 换 `contentViewController` 时 AppKit 会把窗口改成新视图的大小;`NSHostingController` 默认又按
    /// SwiftUI 内容的理想尺寸定自己的大小。搜索还没出结果、没有数据时内容很小,窗口就缩成一小块,
    /// 而且被 `frameAutosaveName` 记住,下次打开还是小的。所以 host 用 `makeWindowSizedHost` 建,
    /// 装好以后再把窗口改回装之前的位置和大小。
    static func install(_ host: NSViewController, in window: NSWindow) {
        let frame = window.frame
        window.contentViewController = host
        window.setFrame(frame, display: true)
    }

    /// 内容区比最小尺寸小时改回默认尺寸并居中。
    static func ensureUsableSize(_ window: NSWindow, defaultSize: NSSize) {
        let content = window.contentRect(forFrameRect: window.frame).size
        guard let size = contentSizeToRestore(current: content, defaultSize: defaultSize) else { return }
        window.setContentSize(size)
        window.center()
    }

    private var window: NSWindow?
    private var actions: ScrapeReviewWindowActions?
    private var presentedSongID: String?

    private override init() { super.init() }

    func show(song: Song, onComplete: ((Song) -> Void)? = nil) {
        if let window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            if presentedSongID == song.id { return }
            if let request = actions?.request {
                request { [weak self] in self?.present(song: song, onComplete: onComplete) }
                return
            }
        }
        present(song: song, onComplete: onComplete)
    }

    private func present(song: Song, onComplete: ((Song) -> Void)?) {
        actions = ScrapeReviewWindowActions()
        presentedSongID = song.id
        let host = makeHost(song: song, onComplete: onComplete)
        let visibleSize = (window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: 1440, height: 900)
        let defaultSize = Self.defaultContentSize(for: visibleSize)
        if let win = window {
            Self.install(host, in: win)
            Self.ensureUsableSize(win, defaultSize: defaultSize)
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = String(localized: "scrape_song")
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbar = nil
        win.backgroundColor = .clear
        win.contentMinSize = Self.minimumContentSize
        // isReleasedWhenClosed=false + delegate.windowShouldClose 让窗口
        // 在用户点红灯后只 hide 不释放,保留 window 引用以便下次复用。
        win.isReleasedWhenClosed = false
        Self.install(host, in: win)
        win.center()
        // 用户拖过的大小和位置照旧记住、下次恢复;记住的比最小尺寸还小就改回默认。
        win.setFrameUsingName(Self.frameAutosaveName)
        win.setFrameAutosaveName(Self.frameAutosaveName)
        Self.ensureUsableSize(win, defaultSize: defaultSize)
        win.delegate = self
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    /// 主动关闭 (SwiftUI 内 applySelectedChanges 后会通过 onCloseRequest
    /// 触发到这里)。
    private func close() {
        actions = nil
        presentedSongID = nil
        window?.orderOut(nil)
        window?.contentViewController = nil
    }

    private func makeHost(song: Song, onComplete: ((Song) -> Void)?) -> NSViewController {
        let view = ScrapeOptionsView(
            song: song,
            onComplete: onComplete,
            onCloseRequest: { [weak self] in self?.close() }, windowActions: actions
        )
        .applyPrimuseEnvironments()
        return Self.makeWindowSizedHost(view)
    }

    /// 窗口大小由窗口自己定(默认尺寸、用户拖的、记住的),不跟 SwiftUI 内容的理想尺寸走。
    static func makeWindowSizedHost<Content: View>(_ view: Content) -> NSHostingController<Content> {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        return host
    }

    // MARK: - NSWindowDelegate

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { @MainActor in
            if let request = self.actions?.request { request { [weak self] in self?.close() } }
            else { self.close() }
        }
        return false // 不真正销毁,只 hide,下次 show() 复用 window
    }
}

/// 设置窗口 —— 用独立 NSWindow 而不是 SwiftUI `Settings {}` scene。
///
/// SwiftUI 的 `Settings` scene 会强制一个原生标题栏 (`.windowStyle(.hiddenTitleBar)`
/// 对它无效), 把自定义内容标题栏顶到原生白条下面。改用 fullSizeContentView +
/// 透明标题栏,让内容铺到窗口最顶,同时保留系统原生窗口按钮。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    static let frameAutosaveName = "PrimuseSettings"
    static let defaultContentSize = NSSize(width: 960, height: 720)
    static let minimumContentSize = NSSize(width: 940, height: 680)

    private let navigation = MacSettingsNavigationModel()
    private var window: NSWindow?

    private override init() { super.init() }

    static func canCloseWindow(_ window: NSWindow) -> Bool {
        window.attachedSheet == nil
    }

    static func configureWindow(
        _ win: NSWindow,
        host: NSViewController,
        autosaveName: String = frameAutosaveName
    ) {
        win.title = String(localized: "settings_title")
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbar = nil
        win.backgroundColor = .clear
        win.contentMinSize = minimumContentSize
        win.minSize = minimumContentSize
        win.isReleasedWhenClosed = false
        ScrapeWindowController.install(host, in: win)
        win.center()
        if !autosaveName.isEmpty {
            win.setFrameUsingName(autosaveName)
            win.setFrameAutosaveName(autosaveName)
        }
        let current = win.contentRect(forFrameRect: win.frame).size
        if current.width < minimumContentSize.width || current.height < minimumContentSize.height {
            win.setContentSize(defaultContentSize)
            win.center()
        }
    }

    /// 打开设置窗口 (Cmd+, / 菜单触发)。已开则置前。
    func show(tab: MacSettingsTab? = nil, settingID: String? = nil) {
        if let settingID, let item = SettingsCatalog.byID[settingID] {
            navigation.select(item: item)
        } else if let tab {
            navigation.select(tab: tab)
        }
        if let win = window {
            if win.contentViewController == nil {
                ScrapeWindowController.install(makeHost(), in: win)
            }
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        Self.configureWindow(win, host: makeHost())
        win.delegate = self
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func makeHost() -> NSViewController {
        ScrapeWindowController.makeWindowSizedHost(
            MacSettingsView(navigation: navigation)
                .applyPrimuseEnvironments()
                .environment(AppServices.shared.serverListeningStats)
                .environment(AppServices.shared.audioCacheSync)
        )
    }

    private func requestClose(_ sender: NSWindow?) {
        let target = sender ?? window
        if let target, !Self.canCloseWindow(target) {
            NSSound.beep()
            return
        }
        _ = target?.makeFirstResponder(nil)
        window?.orderOut(nil)
        window?.contentViewController = nil
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { @MainActor in self.requestClose(sender) }
        return false
    }
}
#endif
