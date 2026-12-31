import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 歌单页「新建」建好就打开那一个。
@MainActor
final class PlaylistCreationTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories = []
    }

    private func makeLibrary() async throws -> MusicLibrary {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistCreation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        return library
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), what)
    }

    /// 在独立的窗口里显示一页，用完收掉。
    private func show(_ root: some View, _ body: (UIViewController) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await body(host)
    }

    private static func navigation(in controller: UIViewController) -> UINavigationController? {
        if let found = controller as? UINavigationController { return found }
        return controller.children.lazy.compactMap { navigation(in: $0) }.first
    }

    func testOnlyAListedPlaylistIsOpened() async throws {
        let library = try await makeLibrary()
        let before = library.playlists.count
        XCTAssertNil(CreatedPlaylist.create(named: " \n ", in: library), "A blank name creates nothing")
        XCTAssertEqual(library.playlists.count, before)

        let created = try XCTUnwrap(CreatedPlaylist.create(named: " Harbour Evenings ", description: "Slow ones", in: library))
        guard case .playlist(let playlist) = created else { return XCTFail("Expected a plain playlist") }
        XCTAssertEqual(library.playlist(id: playlist.id)?.name, "Harbour Evenings")
        XCTAssertEqual(library.playlist(id: playlist.id)?.descriptionText, "Slow ones")

        let smart = SmartPlaylist(name: "Paper Boats")
        XCTAssertFalse(CreatedPlaylist.smart(smart).isListed(in: library))
        library.saveSmartPlaylist(smart)
        XCTAssertTrue(CreatedPlaylist.smart(smart).isListed(in: library))
    }

    func testEnteringANameOpensTheNewPlaylist() async throws {
        let library = try await makeLibrary()
        let services = AppServices.shared
        let model = CreationHost.Model()
        let root = NavigationStack { CreationHost(model: model) }
            .environment(library)
            .environment(services.playerService).environment(services.playerService.audioEngine)
            .environment(services.sourcesStore).environment(services.sourceManager)
            .environment(services.metadataBackfill).environment(services.scraperService)
            .environment(services.scraperSettingsStore).environment(services.themeService)
            .environment(services.batchRemoval).environment(services.musicIntelligence)
            .environment(services.playbackSettingsStore).environment(services.coverTintProvider)
            .environment(services.scanService).environment(services.appleMusic)
        try await show(root) { host in
            try await waitUntil("the list is shown") { Self.navigation(in: host)?.viewControllers.count == 1 }
            model.request = .playlist
            try await waitUntil("asks for the name") {
                host.presentedViewController is UIAlertController && host.presentedViewController?.transitionCoordinator == nil
            }
            let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
            let field = try XCTUnwrap(alert.textFields?.first)
            field.text = "Harbour Evenings"
            field.sendActions(for: .editingChanged)
            try await Task.sleep(for: .milliseconds(100))
            // 系统提示框的按钮没法从测试里点:收掉提示框,执行「新建」登记的动作。
            let create = try XCTUnwrap(alert.actions.first { $0.style == .default })
            let handler = try XCTUnwrap(create.value(forKey: "handler") as AnyObject?)
            host.dismiss(animated: false)
            typealias Handler = @convention(block) (UIAlertAction) -> Void
            unsafeBitCast(handler, to: Handler.self)(create)

            try await waitUntil("the new playlist is opened") { Self.navigation(in: host)?.viewControllers.count == 2 }
            XCTAssertTrue(library.playlists.contains { $0.name == "Harbour Evenings" })
            XCTAssertNil(model.request)
        }
    }

    func testTheRatingPageOpensFromTheSameRequestAndClearsItWhenClosed() async throws {
        let library = try await makeLibrary()
        let model = CreationHost.Model()
        let root = NavigationStack { CreationHost(model: model) }.environment(library)
        try await show(root) { host in
            model.request = .rating
            try await waitUntil("the rating page is shown") {
                host.presentedViewController.map { !($0 is UIAlertController) && $0.transitionCoordinator == nil } ?? false
            }
            host.dismiss(animated: false)
            try await waitUntil("the request is cleared") { host.presentedViewController == nil && model.request == nil }
        }
    }
}

private struct CreationHost: View {
    @Observable
    final class Model {
        var request: PlaylistCreationRequest?
    }

    @Bindable var model: Model

    var body: some View {
        Color.clear.modifier(PlaylistCreationModifier(request: $model.request))
    }
}
