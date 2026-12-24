import AppKit
import SwiftUI
import XCTest
@testable import Primuse

/// 真窗口里的双击(`MultiClickPageGuard`):第一下点在卡片上换成新的一页,第二下落在新页同一位置的按钮上。
/// 鼠标事件和 App 的事件循环一样从队列里取出、交给 `NSApp.sendEvent`,本地监听在这里拦。
/// 新页带 `pmPageEnter`(详情页都带)时,双击的第二下被吞掉;同一时刻点数为 1 的新一下照常按到。
/// 对照组的新页不带换页信号:第二下照样按下新页的按钮 —— 修之前双击歌单就是这样开播的。
@MainActor
final class MacMultiClickPageGuardTests: XCTestCase {
    func testSecondClickOfTheDoubleClickThatOpenedThePageIsDropped() throws {
        let outcome = try clickCardThenClickAgain(secondClickCount: 2, signal: .pageEnter)
        XCTAssertTrue(outcome.opened, "the first click opens the page")
        XCTAssertEqual(outcome.plays, 0, "the second click of that double-click must not press the new page's button")
    }

    func testFreshClickRightAfterThePageOpensStillWorks() throws {
        let outcome = try clickCardThenClickAgain(secondClickCount: 1, signal: .pageEnter)
        XCTAssertTrue(outcome.opened)
        XCTAssertEqual(outcome.plays, 1, "the new page is already pressable; only the rest of the double-click is dropped")
    }

    func testWithoutAPageSignalTheSecondClickLandsOnTheNewPage() throws {
        let outcome = try clickCardThenClickAgain(secondClickCount: 2, signal: .none)
        XCTAssertTrue(outcome.opened)
        XCTAssertEqual(outcome.plays, 1, "control: synthesized double-clicks reach the new page like real ones")
    }

    /// 搜索结果、播放页的队列不是新的一页,换上来时自己说一声:双击的第二下同样不播,新的一下照常。
    func testContentSwappedInPlaceDropsTheSecondClickWhenItSaysSo() throws {
        let doubled = try clickCardThenClickAgain(secondClickCount: 2, signal: .replacement)
        XCTAssertTrue(doubled.opened)
        XCTAssertEqual(doubled.plays, 0)
        let fresh = try clickCardThenClickAgain(secondClickCount: 1, signal: .replacement)
        XCTAssertEqual(fresh.plays, 1)
    }

    func testDoubleClickOnAPageThatIsAlreadyOpenStillReachesIt() throws {
        let probe = MultiClickProbeModel()
        probe.opened = true
        try withProbeWindow(probe, signal: .pageEnter) { window in
            try click(count: 1, in: window)
            pump(for: 0.12)
            try click(count: 2, in: window)
            pump(for: 0.3)
        }
        XCTAssertEqual(probe.plays, 2)
    }

    // MARK: - Helpers

    private struct Outcome {
        let opened: Bool
        let plays: Int
    }

    private func clickCardThenClickAgain(secondClickCount: Int, signal: NewContentSignal) throws -> Outcome {
        let probe = MultiClickProbeModel()
        try withProbeWindow(probe, signal: signal) { window in
            try click(count: 1, in: window)
            // 双击两下之间人手的间隔。
            pump(for: 0.12)
            try click(count: secondClickCount, in: window)
            pump(for: 0.3)
        }
        return Outcome(opened: probe.opened, plays: probe.plays)
    }

    private func withProbeWindow(
        _ probe: MultiClickProbeModel,
        signal: NewContentSignal,
        _ body: (NSWindow) throws -> Void
    ) throws {
        MacMultiClickPageMonitor.shared.install()
        // 不激活 App 的面板,放在屏幕外:不抢主人桌面的焦点,也不在屏幕上闪。
        let window = NSPanel(
            contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = FirstMouseHostingView(rootView: MultiClickProbeView(probe: probe, signal: signal))
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        pump(for: 0.4)
        try body(window)
    }

    /// 在窗口正中按一下:按下、松开都排进 App 的事件队列。
    private func click(count: Int, in window: NSWindow) throws {
        let point = NSPoint(x: 150, y: 150)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0
            ))
            NSApp.postEvent(event, atStart: false)
        }
        pump(for: 0.05)
    }

    /// 像 App 的事件循环那样取事件交给 `NSApp.sendEvent`,顺带让 SwiftUI 更新。
    private func pump(for seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let event = NSApp.nextEvent(
                matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true
            ) {
                NSApp.sendEvent(event)
            }
        }
    }
}

@MainActor @Observable
private final class MultiClickProbeModel {
    var opened = false
    var plays = 0
}

/// 新内容怎么说自己换上来了:不说、详情页入场、原地换掉的(搜索结果、盖上来的队列)自己说。
private enum NewContentSignal {
    case none, pageEnter, replacement
}

/// 卡片点一下换成新的一页;新页同一位置是个按钮,按一下记一次「播放」。
private struct MultiClickProbeView: View {
    let probe: MultiClickProbeModel
    let signal: NewContentSignal

    var body: some View {
        ZStack {
            if probe.opened {
                switch signal {
                case .none: playButton
                case .pageEnter: playButton.pmPageEnter()
                case .replacement: playButton.onAppear { TapTargetReplacement.note() }
                }
            } else {
                Button { probe.opened = true } label: { square(.blue) }
                    .buttonStyle(.plain)
            }
        }
        .frame(width: 300, height: 300)
    }

    private var playButton: some View {
        Button { probe.plays += 1 } label: { square(.green) }
            .buttonStyle(.plain)
    }

    private func square(_ color: Color) -> some View {
        Rectangle().fill(color).frame(width: 300, height: 300).contentShape(Rectangle())
    }
}

/// 窗口不是主窗口时第一下也交给内容(面板不会成为主窗口)。
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
