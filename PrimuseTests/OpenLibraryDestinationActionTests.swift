import SwiftUI
import XCTest
@testable import Primuse
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 「切到资料库某处」的环境动作(`OpenLibraryDestinationAction`)。照 `ContentView` 的注入写法搭一棵小树:
/// 根视图读一个跟读者无关的值、每次求值换处理函数,读者套在按值比较的外壳里(同 `HomeTabPage`、`LibraryTabPage`)。
/// 根视图重算时读者不该跟着重算;读者手里那份动作在尺寸、导航变了之后调用,走的必须是最新一次求值的处理函数。
@MainActor
final class OpenLibraryDestinationActionTests: XCTestCase {
    func testUnrelatedRootUpdatesDoNotRerunTheReaderBehindAnEquatableShell() async throws {
        // 先确认这棵树看得见失效:每次求值换一个新持有者(身份跟着变),读者每次都会重算。
        let freshDelta = try await unrelatedUpdates(20, freshHolderEachUpdate: true)
        XCTAssertGreaterThanOrEqual(freshDelta.root, 20, "the root has to re-evaluate for the probe to mean anything")
        XCTAssertGreaterThanOrEqual(freshDelta.reader, 20, "a new action identity on every update reaches the reader")
        XCTAssertEqual(freshDelta.control, 0)

        let delta = try await unrelatedUpdates(20, freshHolderEachUpdate: false)
        XCTAssertGreaterThanOrEqual(delta.root, 20)
        XCTAssertEqual(delta.reader, 0, "the reader behind the equatable shell must not re-evaluate")
        XCTAssertEqual(delta.control, 0)
    }

    private func unrelatedUpdates(_ count: Int, freshHolderEachUpdate: Bool) async throws -> LinkProbeHarness.Delta {
        let harness = try await LinkProbeHarness(freshHolderEachUpdate: freshHolderEachUpdate)
        defer { harness.tearDown() }
        return try await harness.runUnrelatedUpdates(count)
    }

    func testReaderActionRunsTheLatestHandlerAfterSizeAndNavigationChanges() async throws {
        let harness = try await LinkProbeHarness(freshHolderEachUpdate: false)
        defer { harness.tearDown() }
        let readerBodies = harness.counts.readerBodies
        // 读者只在第一次求值时拿到动作,之后一直用这一份。
        let action = try XCTUnwrap(harness.counts.readerAction)

        action(.section(.songs))
        XCTAssertEqual(harness.counts.opened.last, LinkProbeOpened(link: .section(.songs), width: 320, navigation: "home"))

        harness.driver.width = 480
        try await harness.settle()
        action(.section(.albums))
        XCTAssertEqual(harness.counts.opened.last, LinkProbeOpened(link: .section(.albums), width: 480, navigation: "home"))

        harness.driver.navigation = "library"
        try await harness.settle()
        action(.song("probe-song"))
        XCTAssertEqual(harness.counts.opened.last, LinkProbeOpened(link: .song("probe-song"), width: 480, navigation: "library"))

        XCTAssertEqual(harness.counts.readerBodies, readerBodies, "size and navigation changes must not re-run the reader")
        XCTAssertEqual(harness.counts.readerAction, action)
        XCTAssertEqual(harness.counts.opened.count, 3, "each call runs exactly one handler")
    }

    func testActionEqualityFollowsTheHolderAndCallsTheLatestHandler() {
        let recorder = LinkProbeRecorder()
        let holder = OpenLibraryDestinationAction.Holder()
        let first = holder.updating { recorder.first.append($0) }
        let second = holder.updating { recorder.second.append($0) }
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, OpenLibraryDestinationAction.Holder().updating { _ in })

        first(.root)
        XCTAssertEqual(recorder.first, [])
        XCTAssertEqual(recorder.second, [.root])
    }
}

@MainActor
private final class LinkProbeRecorder {
    var first: [LibraryDeepLink] = []
    var second: [LibraryDeepLink] = []
}

private struct LinkProbeOpened: Equatable {
    let link: LibraryDeepLink
    let width: CGFloat
    let navigation: String
}

@MainActor @Observable
private final class LinkProbeDriver {
    var unrelated = 0
    var width: CGFloat = 320
    var navigation = "home"
}

@MainActor
private final class LinkProbeCounts {
    var root = 0
    var readerBodies = 0
    var control = 0
    var readerAction: OpenLibraryDestinationAction?
    var opened: [LinkProbeOpened] = []

    func noteRoot() { root += 1 }
    func noteControl() { control += 1 }
    func noteReader(_ action: OpenLibraryDestinationAction?) {
        readerBodies += 1
        readerAction = action
    }
}

/// 同 `ContentView`:根视图读一个跟读者无关的值和导航状态,用 `.onOpenLibraryDestination` 注入,
/// 处理函数抓住这次求值的尺寸与导航。对照组每次求值换一个新持有者,直接写进环境。
private struct LinkProbeRoot: View {
    let driver: LinkProbeDriver
    let counts: LinkProbeCounts
    let freshHolderEachUpdate: Bool

    var body: some View {
        let _ = counts.noteRoot()
        let unrelated = driver.unrelated
        let navigation = driver.navigation
        GeometryReader { proxy in
            let width = proxy.size.width
            let handler: @MainActor (LibraryDeepLink) -> Void = { [counts] link in
                counts.opened.append(LinkProbeOpened(link: link, width: width, navigation: navigation))
            }
            let content = VStack(spacing: 0) {
                Text(verbatim: "\(unrelated)")
                LinkProbeShell(counts: counts)
                    .equatable()
            }
            if freshHolderEachUpdate {
                content.environment(\.openLibraryDestination, OpenLibraryDestinationAction.Holder().updating(handler))
            } else {
                content.onOpenLibraryDestination(handler)
            }
        }
        .frame(width: driver.width, height: 160)
    }
}

/// 按值比较的外壳,同 `HomeTabPage`:输入没变时自己的 body 不重跑。
private struct LinkProbeShell: View, @MainActor Equatable {
    let counts: LinkProbeCounts

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.counts === rhs.counts
    }

    var body: some View {
        VStack(spacing: 0) {
            LinkProbeReader(counts: counts)
            LinkProbeControl(counts: counts)
        }
    }
}

private struct LinkProbeReader: View {
    let counts: LinkProbeCounts
    @Environment(\.openLibraryDestination) private var openLibraryDestination

    var body: some View {
        let _ = counts.noteReader(openLibraryDestination)
        Text(verbatim: openLibraryDestination == nil ? "none" : "ready")
    }
}

private struct LinkProbeControl: View {
    let counts: LinkProbeCounts

    var body: some View {
        let _ = counts.noteControl()
        Text(verbatim: "control")
    }
}

@MainActor
private final class LinkProbeHarness {
    struct Delta {
        let root: Int
        let reader: Int
        let control: Int
    }

    let driver: LinkProbeDriver
    let counts: LinkProbeCounts
    #if os(iOS)
    private let window: UIWindow
    private let host: UIHostingController<LinkProbeRoot>
    #elseif os(macOS)
    private let window: NSWindow
    private let host: NSHostingView<LinkProbeRoot>
    #endif

    init(freshHolderEachUpdate: Bool) async throws {
        let driver = LinkProbeDriver()
        let counts = LinkProbeCounts()
        self.driver = driver
        self.counts = counts
        let root = LinkProbeRoot(driver: driver, counts: counts, freshHolderEachUpdate: freshHolderEachUpdate)
        #if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 600, height: 200)
        host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.isHidden = false
        #elseif os(macOS)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: root)
        window.contentView = host
        window.orderFront(nil)
        #endif
        try await settle()
    }

    func settle() async throws {
        layout()
        try await Task.sleep(for: .milliseconds(30))
        layout()
    }

    func runUnrelatedUpdates(_ count: Int) async throws -> Delta {
        let root = counts.root, reader = counts.readerBodies, control = counts.control
        for _ in 0..<count {
            driver.unrelated += 1
            try await settle()
        }
        return Delta(root: counts.root - root, reader: counts.readerBodies - reader, control: counts.control - control)
    }

    func tearDown() {
        #if os(iOS)
        window.isHidden = true
        window.rootViewController = nil
        #elseif os(macOS)
        window.contentView = nil
        window.orderOut(nil)
        window.close()
        #endif
    }

    private func layout() {
        #if os(iOS)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        #elseif os(macOS)
        host.layoutSubtreeIfNeeded()
        #endif
    }
}
