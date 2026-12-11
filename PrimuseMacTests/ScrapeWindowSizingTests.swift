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
}
