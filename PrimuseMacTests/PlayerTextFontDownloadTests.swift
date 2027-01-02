import AppKit
import CoreText
import os
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// Mac 上打开歌词字体设置曾经一个字体弹一次下载提示(REQ-598)。打开、滚动、画预览、开机和随 iCloud 同步来的
/// 选中值都不许引出下载,只有用户点了某个字体才下。「有没有弹窗」测不出来,这里看的是会引出弹窗的那几件事:
/// 点名要了哪些字体、画出来的是不是系统字体、有没有去激活。
@MainActor
final class PlayerTextFontDownloadTests: XCTestCase {
    private static let weights: [Font.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]

    /// 一台随便改的 Mac:名单里有什么、名单外装着什么,记下点过哪些名。
    private final class FakeMac: @unchecked Sendable {
        private struct State { var listed: Set<String>; var unlisted: Set<String>; var asked: Set<String> = [] }
        private let state: OSAllocatedUnfairLock<State>

        init(listed: Set<String> = [], unlisted: Set<String> = []) {
            state = .init(initialState: State(listed: listed, unlisted: unlisted))
        }

        var asked: Set<String> { state.withLock { $0.asked } }
        func set(listed: Set<String>) { state.withLock { $0.listed = listed } }

        func catalog() -> InstalledFontCatalog {
            InstalledFontCatalog(
                builtInNames: PlayerTextFont.Builtin.namesComingWithMacOS,
                listing: { self.state.withLock { $0.listed } },
                probe: { name in self.state.withLock { $0.asked.insert(name); return $0.unlisted.contains(name) } }
            )
        }
    }

    private func use(_ mac: FakeMac) {
        MacFonts.replacementForTesting = mac.catalog()
    }

    override func tearDown() async throws {
        MacFonts.replacementForTesting = nil
        try await super.tearDown()
    }

    private var checkedFonts: [PlayerTextFont.Builtin] { PlayerTextFont.Builtin.allCases.filter { $0.lookupName != nil } }

    // MARK: - 画

    /// 调用方说「能用」也一样:没有的字体画系统字体,不按名字去画。
    func testAFontThatIsNotOnThisMacIsDrawnWithTheSystemFont() {
        let mac = FakeMac()
        use(mac)
        XCTAssertEqual(checkedFonts.count, 28, "PingFang and the Western fonts count too, not only the downloadable ones")
        for builtin in checkedFonts {
            let typeface = LyricsTypeface(family: .builtin(builtin), isAvailable: true)
            for weight in Self.weights {
                XCTAssertEqual(PlayerTextFont.builtin(builtin).font(size: 22, weight: weight), .system(size: 22, weight: weight), builtin.rawValue)
                let system = LyricsTypeface.system.nsFont(size: 22, weight: weight)
                XCTAssertEqual(typeface.nsFont(size: 22, weight: weight).fontName, system.fontName, builtin.rawValue)
            }
            XCTAssertGreaterThan(typeface.textWidth("字A", size: 22, weight: .semibold), 0)
        }
        let missing = PlayerTextFont.imported(postScriptName: "HanziPenSC-W3")
        XCTAssertEqual(missing.font(size: 22), .system(size: 22, weight: .regular), "an imported font is never looked up by name")
        XCTAssertTrue(mac.asked.isSubset(of: PlayerTextFont.Builtin.namesComingWithMacOS), "\(mac.asked)")
    }

    func testFontsOnThisMacAreStillDrawn() {
        let mac = FakeMac(listed: ["Klee-Medium", "PingFangSC-Semibold"], unlisted: ["IowanOldStyle-Roman"])
        use(mac)
        XCTAssertEqual(PlayerTextFont.builtin(.klee).font(size: 22), .custom("Klee-Medium", fixedSize: 22).weight(.regular))
        XCTAssertEqual(PlayerTextFont.builtin(.iowan).font(size: 22), .custom("Iowan Old Style", fixedSize: 22).weight(.regular),
                       "installed, though the system leaves it out of its list")
        XCTAssertEqual(PlayerTextFont.builtin(.pingFang).font(size: 22, weight: .bold), .custom("PingFangSC-Semibold", fixedSize: 22))
        XCTAssertEqual(PlayerTextFont.builtin(.serif).font(size: 22), .system(size: 22, weight: .regular, design: .serif))
    }

    // MARK: - 打开选择器

    func testOpeningTheListOnAMacWithoutTheFontsAsksForNothing() async {
        let mac = FakeMac()
        use(mac)
        let activations = OSAllocatedUnfairLock(initialState: 0)
        let library = PlayerTextFontLibrary(loadsImportedFonts: false, activation: { _, _, _ in
            activations.withLock { $0 += 1 }
            return false
        })
        for _ in 0..<3 { await library.preparePreviews() }
        for builtin in checkedFonts {
            XCTAssertEqual(library.state(of: .builtin(builtin)), .needsDownload, builtin.rawValue)
            XCTAssertFalse(library.isAvailable(.builtin(builtin)), builtin.rawValue)
        }
        for builtin in [PlayerTextFont.Builtin.system, .serif, .rounded] {
            XCTAssertEqual(library.state(of: .builtin(builtin)), .available)
        }
        XCTAssertTrue(mac.asked.isSubset(of: PlayerTextFont.Builtin.namesComingWithMacOS), "\(mac.asked)")
        XCTAssertEqual(activations.withLock { $0 }, 0)
    }

    /// 设置页和「更多」里的弹层放的是同一个视图:真的排出来、滚到底,也没有点过别的名。
    func testLayingOutAndScrollingTheRealPickerAsksForNothing() async throws {
        let mac = FakeMac()
        use(mac)
        let hosting = NSHostingView(rootView: ScrollView { LyricsLanguageFontPicker().padding(16) }.frame(width: 460, height: 520))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 520), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        for step in 0..<12 {
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
            if let scroll = Self.scrollView(in: hosting), let document = scroll.documentView {
                let bottom = max(0, document.frame.height - scroll.contentView.bounds.height)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom * CGFloat(step) / 11))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(mac.asked.isSubset(of: PlayerTextFont.Builtin.namesComingWithMacOS), "\(mac.asked)")
        XCTAssertFalse(mac.asked.isEmpty, "the previews were looked up")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    func testReopeningTheListFollowsFontsRemovedInFontBook() async {
        let mac = FakeMac(listed: ["Klee-Medium"])
        use(mac)
        let library = PlayerTextFontLibrary(loadsImportedFonts: false, activation: { _, _, _ in false })
        await library.preparePreviews()
        XCTAssertEqual(library.state(of: .builtin(.klee)), .available)
        mac.set(listed: [])
        await library.preparePreviews()
        XCTAssertEqual(library.state(of: .builtin(.klee)), .needsDownload)
        XCTAssertEqual(PlayerTextFont.builtin(.klee).font(size: 22), .system(size: 22, weight: .regular))
    }

    // MARK: - 下载

    func testOnlyAChoiceByTheUserMayDownload() async {
        use(FakeMac())
        let requests = OSAllocatedUnfairLock(initialState: [[String]]())
        let library = PlayerTextFontLibrary(loadsImportedFonts: false, activation: { names, userRequested, _ in
            XCTAssertTrue(userRequested)
            requests.withLock { $0.append(names) }
            return names.first != "WeibeiSC-Bold"
        })
        // 开机、打开窗口、别的设备同步来的选中值走的都是这一句。
        for builtin in PlayerTextFont.Builtin.allCases { library.prepare(.builtin(builtin)) }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(requests.withLock { $0 }, [])
        XCTAssertEqual(library.state(of: .builtin(.xingkai)), .needsDownload, "a stored selection shows no download and no failure")

        // 点了哪个只下哪个;系统自带却不在这台 Mac 上的也下得了。
        for builtin in [PlayerTextFont.Builtin.xingkai, .iowan, .weibei] {
            library.prepare(.builtin(builtin), userRequested: true)
            XCTAssertEqual(library.state(of: .builtin(builtin)), .downloading(0))
        }
        for _ in 0..<10_000 where library.state(of: .builtin(.weibei)) != .failed || !library.isAvailable(.builtin(.iowan)) { await Task.yield() }
        XCTAssertEqual(library.state(of: .builtin(.xingkai)), .available)
        XCTAssertEqual(library.state(of: .builtin(.iowan)), .available)
        XCTAssertEqual(library.state(of: .builtin(.weibei)), .failed)
        XCTAssertEqual(requests.withLock { Set($0) }, [["STXingkaiSC-Light", "STXingkaiSC-Bold"], ["IowanOldStyle-Roman"], ["WeibeiSC-Bold"]])
    }

    func testActivationStopsWhereADownloadWouldStart() {
        for state in [CTFontDescriptorMatchingState.willBeginDownloading, .downloading] {
            XCTAssertFalse(PlayerTextFontLibrary.continuesMatching(state, userRequested: false))
            XCTAssertTrue(PlayerTextFontLibrary.continuesMatching(state, userRequested: true))
        }
        for state in [CTFontDescriptorMatchingState.didBegin, .willBeginQuerying, .didMatch, .didFinish] {
            XCTAssertTrue(PlayerTextFontLibrary.continuesMatching(state, userRequested: false))
        }
    }

    // MARK: - 真的 CoreText

    /// 不许下载的点名认得出装着的,认得出没有的,而且一个字体都不会多出来。
    func testTheGuardedLookupAgreesWithThisMac() {
        let before = Set(CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? [])
        XCTAssertFalse(before.isEmpty)
        XCTAssertFalse(MacFonts.findsWithoutDownloading("Primuse-NoSuchFont"))
        for name in before.sorted().filter({ !$0.hasPrefix(".") }).prefix(40) {
            XCTAssertTrue(MacFonts.findsWithoutDownloading(name), name)
        }
        for name in checkedFonts.compactMap(\.lookupName) where before.contains(name) {
            XCTAssertTrue(MacFonts.system.contains(name), name)
        }
        XCTAssertEqual(Set(CTFontManagerCopyAvailablePostScriptNames() as? [String] ?? []), before)
    }
}
