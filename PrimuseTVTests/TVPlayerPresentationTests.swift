#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVPlayerPresentationCenterTests: XCTestCase {
    func testFreshPresentationStartsANewSessionAndRefocusKeepsIt() {
        let center = TVPlayerPresentationCenter()
        let root = UUID()
        center.pushHost(root)
        let initialSession = center.sessionID
        center.present()
        XCTAssertTrue(center.isPresented)
        XCTAssertEqual(center.presenterID, root)
        XCTAssertTrue(center.shouldPresent(hostID: root))
        XCTAssertNotEqual(center.sessionID, initialSession)
        XCTAssertEqual(center.focusRequest, TVPlayerFocusRequest(serial: 1, focus: .primary))

        let session = center.sessionID
        center.present(focus: .scrubber)
        XCTAssertEqual(center.sessionID, session, "Long-pressing inside the player must not rebuild it")
        XCTAssertEqual(center.focusRequest, TVPlayerFocusRequest(serial: 2, focus: .scrubber))
    }

    func testPlayerStaysWithItsPresenterAndResetsWhenThatLayerGoesAway() {
        let center = TVPlayerPresentationCenter()
        let root = UUID()
        let album = UUID()
        let options = UUID()
        center.pushHost(root)
        center.pushHost(album)
        center.present()
        XCTAssertEqual(center.presenterID, album)
        center.pushHost(options)
        XCTAssertTrue(center.shouldPresent(hostID: album))
        XCTAssertFalse(center.shouldPresent(hostID: options))
        center.popHost(options)
        XCTAssertTrue(center.isPresented)
        center.popHost(album)
        XCTAssertFalse(center.isPresented)
        XCTAssertNil(center.presenterID)
        XCTAssertFalse(center.shouldPresent(hostID: root))
    }

    func testNothingPresentsBeforeAnyLayerAppears() {
        let center = TVPlayerPresentationCenter()
        center.present()
        XCTAssertFalse(center.isPresented)
        center.dismiss()
        XCTAssertFalse(center.isPresented)
    }

    func testClassicTopBarNeverSwallowsTheMenuButton() {
        let controller = TVSidebarExitController()
        XCTAssertFalse(controller.shouldConsumeWindowMenuPress(in: nil))
        // 侧栏外壳不在用(经典顶栏):焦点更新不算数,返回键一律放行。
        controller.updateFocus(inSidebar: true)
        XCTAssertFalse(controller.interceptsExit)
        XCTAssertFalse(controller.shouldConsumeWindowMenuPress(in: nil))
    }
}

/// 宿主修饰器真的把播放页盖在最上面那一层上。`TVPlayerPresentationCenter.shared` 是全局的:
/// 每个用例收尾时关掉播放页和弹出的页,别把宿主留在栈上。
@MainActor
final class TVPlayerCoverHostTests: XCTestCase {
    @Observable final class Probe {
        var showsPage = false
    }

    private struct Harness: View {
        let probe: Probe

        var body: some View {
            Color.clear
                .tvFullScreenCover(isPresented: Binding(get: { probe.showsPage }, set: { probe.showsPage = $0 })) {
                    Color.black.ignoresSafeArea()
                }
                .modifier(TVPlayerCoverHost())
        }
    }

    func testPlayerCoversTheTopmostPageAndClosingReturnsToIt() async throws {
        let store = try makeStore()
        let probe = Probe()
        try await withHost(probe: probe, store: store) { host in
            probe.showsPage = true
            let page = try await waitFor { host.presentedViewController }
            TVPlayerPresentationCenter.shared.present()
            _ = try await waitFor { page.presentedViewController }
            XCTAssertTrue(TVPlayerPresentationCenter.shared.isPresented)
            XCTAssertTrue(host.presentedViewController === page,
                          "The player is presented by the page on top instead of replacing it")
            TVPlayerPresentationCenter.shared.dismiss()
            try await waitUntil { page.presentedViewController == nil }
            XCTAssertTrue(host.presentedViewController === page,
                          "Closing the player returns to the page it was opened from")
        }
    }

    func testPlayerClosesWhenThePlayQueueEnds() async throws {
        let store = try makeStore()
        store.nowPlaying.songID = "queue-ending"
        store.nowPlaying.title = "Queue Ending"
        store.hasNowPlaying = true
        try await withHost(probe: Probe(), store: store) { host in
            TVPlayerPresentationCenter.shared.present()
            _ = try await waitFor { host.presentedViewController }
            store.hasNowPlaying = false
            try await waitUntil {
                !TVPlayerPresentationCenter.shared.isPresented && host.presentedViewController == nil
            }
        }
    }

    // MARK: - 辅助

    private func makeStore() throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: directory)
        let store = TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory),
                            library: library,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor [weak library] in
            if library == nil { try? FileManager.default.removeItem(at: directory) }
        }
        return store
    }

    private func withHost(
        probe: Probe,
        store: TVStore,
        run: (UIViewController) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let host = UIHostingController(rootView: Harness(probe: probe)
            .environment(store)
            .environment(MusicIntelligenceService())
            .environment(TVThemeState.shared)
            .environment(TVAppearanceState()))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(300))
        var failure: Error?
        do {
            try await run(host)
        } catch {
            failure = error
        }
        TVPlayerPresentationCenter.shared.dismiss()
        probe.showsPage = false
        try? await waitUntil { host.presentedViewController == nil }
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
        store.engine.stop()
        if let failure { throw failure }
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the presentation to settle")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitFor<T: AnyObject>(timeout: Duration = .seconds(3), _ value: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let found = value() { return found }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(value(), "Timed out waiting for the presented view controller")
    }
}
#endif
