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
    static let frameAutosaveName = "PrimuseScrapeOptions.v2"

    static func defaultContentSize(for visibleSize: NSSize) -> NSSize {
        NSSize(
            width: min(880, max(640, (visibleSize.width * 0.75).rounded())),
            height: min(800, max(560, (visibleSize.height * 0.88).rounded()))
        )
    }

    private var window: NSWindow?
    private var actions: ScrapeReviewWindowActions?
    private var presentedSongID: String?

    private override init() { super.init() }

    func show(song: Song, onComplete: ((Song) -> Void)? = nil) {
        if let window, window.isVisible {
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
        if let win = window {
            win.contentViewController = host
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let visibleSize = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: 1440, height: 900)
        let defaultSize = Self.defaultContentSize(for: visibleSize)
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
        win.minSize = NSSize(width: 640, height: 520)
        win.center()
        win.setFrameAutosaveName(Self.frameAutosaveName)
        // isReleasedWhenClosed=false + delegate.windowShouldClose 让窗口
        // 在用户点红灯后只 hide 不释放,保留 window 引用以便下次复用。
        win.isReleasedWhenClosed = false
        win.contentViewController = host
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
        return NSHostingController(rootView: view)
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

    private let navigation = MacSettingsNavigationModel()
    private var window: NSWindow?

    private override init() { super.init() }

    /// 打开设置窗口 (Cmd+, / 菜单触发)。已开则置前。
    func show(tab: MacSettingsTab? = nil, settingID: String? = nil) {
        if let settingID, let item = SettingsCatalog.byID[settingID] {
            navigation.select(item: item)
        } else if let tab {
            navigation.select(tab: tab)
        }
        if let win = window {
            if win.contentViewController == nil {
                win.contentViewController = makeHost()
            }
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbar = nil
        win.backgroundColor = .clear
        win.minSize = NSSize(width: 940, height: 680)
        win.center()
        win.setFrameAutosaveName("PrimuseSettings")
        win.isReleasedWhenClosed = false
        win.contentViewController = makeHost()
        win.delegate = self
        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func makeHost() -> NSViewController {
        NSHostingController(
            rootView: MacSettingsView(navigation: navigation)
                .applyPrimuseEnvironments()
                .environment(AppServices.shared.audioCacheSync)
        )
    }

    private func close() {
        window?.orderOut(nil)
        window?.contentViewController = nil
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { @MainActor in self.close() }
        return false
    }
}
#endif
