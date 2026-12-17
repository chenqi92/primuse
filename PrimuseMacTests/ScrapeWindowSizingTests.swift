import AppKit
import SwiftUI
import XCTest
@testable import Primuse

/// Mac 刮削窗口的大小:默认尺寸随屏幕放大,内容很小(还没出结果、没有数据)时窗口不跟着缩小,
/// 以前记住的小窗口打开时改回默认尺寸。
@MainActor
final class ScrapeWindowSizingTests: XCTestCase {
    func testDefaultContentSizeScalesUpAndClampsToScreen() {
        let roomy = ScrapeWindowController.defaultContentSize(for: NSSize(width: 1512, height: 940))
        XCTAssertEqual(roomy, NSSize(width: 960, height: 846))

        let large = ScrapeWindowController.defaultContentSize(for: NSSize(width: 2560, height: 1400))
        XCTAssertEqual(large, NSSize(width: 960, height: 920))

        let compact = ScrapeWindowController.defaultContentSize(for: NSSize(width: 1280, height: 720))
        XCTAssertEqual(compact, NSSize(width: 960, height: 648))

        let tiny = ScrapeWindowController.defaultContentSize(for: NSSize(width: 1024, height: 560))
        XCTAssertLessThanOrEqual(tiny.height, 560)
    }

    func testOnlyTooSmallContentIsRestoredToTheDefault() {
        let defaultSize = NSSize(width: 960, height: 846)
        XCTAssertEqual(
            ScrapeWindowController.contentSizeToRestore(current: NSSize(width: 580, height: 540), defaultSize: defaultSize),
            defaultSize
        )
        XCTAssertEqual(
            ScrapeWindowController.contentSizeToRestore(current: NSSize(width: 900, height: 420), defaultSize: defaultSize),
            defaultSize
        )
        XCTAssertNil(
            ScrapeWindowController.contentSizeToRestore(current: NSSize(width: 720, height: 640), defaultSize: defaultSize)
        )
    }

    func testInstallingSmallContentKeepsTheWindowSize() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 800),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = window.frame.size

        // 没有数据时刮削页的理想尺寸很小;装进窗口后窗口不能跟着缩成这么大。
        let host = ScrapeWindowController.makeWindowSizedHost(Text(verbatim: "-").frame(width: 120, height: 80))
        ScrapeWindowController.install(host, in: window)
        XCTAssertEqual(window.frame.size, before)

        let next = ScrapeWindowController.makeWindowSizedHost(Text(verbatim: "+").frame(idealWidth: 580, idealHeight: 540))
        ScrapeWindowController.install(next, in: window)
        XCTAssertEqual(window.frame.size, before)
    }

    func testRememberedTinyWindowIsRestoredOnOpen() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let defaultSize = NSSize(width: 960, height: 846)
        ScrapeWindowController.ensureUsableSize(window, defaultSize: defaultSize)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, defaultSize)
    }

    func testTitleBarAnchorDefersCrossSubtreeButtonMoveOutOfLayoutPass() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        defer {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }

        let chrome = VStack(spacing: 0) {
            HStack {
                PMStandardWindowButtonArea()
                Spacer()
            }
            .frame(height: 52)
            .padding(.horizontal, 14)
            Spacer()
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(PMWindowChromeConfigurator())

        let host = NSHostingView(rootView: chrome)
        window.contentView = host
        let closeButton = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let titlebarContainer = try XCTUnwrap(closeButton.superview)

        for size in [NSSize(width: 900, height: 760), NSSize(width: 680, height: 540), NSSize(width: 1040, height: 820)] {
            window.setContentSize(size)
            host.frame = NSRect(origin: .zero, size: size)
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            // 布局收尾当下外层标题栏子树不能被 anchor.layout() 反向标脏。
            XCTAssertFalse(titlebarContainer.needsLayout, "Anchor layout must not re-dirty NSTitlebarView mid-pass")

            for _ in 0..<10 {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                let midY = titlebarContainer.convert(closeButton.frame, to: nil).midY
                if abs(midY - (size.height - 26)) <= 1.5 { break }
            }
            let buttonMidY = titlebarContainer.convert(closeButton.frame, to: nil).midY
            XCTAssertEqual(buttonMidY, size.height - 26, accuracy: 1.5)
        }
    }

    func testCrashSummaryIncludesExceptionNameReasonAndFrames() {
        let exception = NSException(
            name: .internalInconsistencyException,
            reason: "Layout still needs update after calling -[NSTitlebarView layout]",
            userInfo: nil
        )
        let summary = MacTaskExceptionGuard.crashSummary(prefix: "AppKit _crashOnException:", for: exception)
        XCTAssertTrue(summary.contains("AppKit _crashOnException:"))
        XCTAssertTrue(summary.contains("NSInternalInconsistencyException: Layout still needs update"))
        XCTAssertTrue(summary.contains("Thrown at:"))
    }
}
