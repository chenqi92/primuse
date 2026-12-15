import Foundation
#if os(macOS)
import AppKit
#endif

/// 双击、三击是连着的一串点(按下时点数依次是 1、2、3)。这一串的第一下就换了页 —— 点卡片进歌单、专辑、
/// 艺人,点侧栏,点返回 —— 后面几下不再交给新的那一页:页面换得比第二下快,双击打开歌单时第二下正好落在
/// 刚出来的歌曲行(双击是播放)或「播放」键上,歌单还没看到就开播了。
/// 只吞同一串里换页之后的那几下(连同它们的松开、拖动);点数回到 1 的新一下照常。
/// 只在 Mac 上接到鼠标事件(`MacMultiClickPageMonitor`);判断本身不分平台,单元测试在 iPhone 模拟器上跑。
struct MultiClickPageGuard: Equatable, Sendable {
    enum Phase: Sendable {
        case down
        case up
        case dragged
    }

    /// 这一串第一下按下时的页序号和窗口。
    private var sequencePage: Int?
    private var sequenceWindow: Int?
    /// 这一串已经吞掉了一下:之后的松开、拖动和后面几下一起吞,直到新的一串。
    private(set) var isSwallowing = false

    /// 这一下能不能交给窗口。`clickCount` 只看按下;`page` 是现在的页序号,每换一页加一。
    mutating func admits(_ phase: Phase, clickCount: Int, window: Int, page: Int) -> Bool {
        guard phase == .down else { return !isSwallowing }
        if clickCount <= 1 || window != sequenceWindow {
            sequencePage = page
            sequenceWindow = window
            isSwallowing = false
            return true
        }
        if isSwallowing { return false }
        guard let sequencePage, sequencePage != page else { return true }
        isSwallowing = true
        return false
    }
}

#if os(macOS)
/// 把 `MultiClickPageGuard` 接到 App 的鼠标左键事件上。换页的地方(详情栈、侧栏换页、页内打开的详情)
/// 调 `pageDidChange()`;主窗口详情区出现时装上监听。
@MainActor
final class MacMultiClickPageMonitor {
    static let shared = MacMultiClickPageMonitor()

    private var page = 0
    private var state = MultiClickPageGuard()
    private var monitor: Any?

    func pageDidChange() {
        page &+= 1
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { event in
            let phase: MultiClickPageGuard.Phase = switch event.type {
            case .leftMouseDown: .down
            case .leftMouseUp: .up
            default: .dragged
            }
            // 拖动事件不能读 clickCount。
            let clickCount = phase == .dragged ? 0 : event.clickCount
            let window = event.windowNumber
            // 本地事件监听在主线程同步回调, SDK 没标 @MainActor。
            let admitted = MainActor.assumeIsolated {
                MacMultiClickPageMonitor.shared.admits(phase, clickCount: clickCount, window: window)
            }
            return admitted ? event : nil
        }
    }

    private func admits(_ phase: MultiClickPageGuard.Phase, clickCount: Int, window: Int) -> Bool {
        state.admits(phase, clickCount: clickCount, window: window, page: page)
    }
}
#endif
