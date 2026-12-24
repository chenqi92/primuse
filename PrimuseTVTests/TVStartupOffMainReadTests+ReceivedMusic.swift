#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import Vision
import XCTest
@testable import PrimuseTV

/// Apple TV「查看收到的音乐」:歌在主线程外读,目录答不了时转圈,不说没有歌。
extension TVStartupOffMainReadTests {
    private func receivedSongs(_ count: Int) -> [Song] {
        (0..<count).map { index in
            Song(id: "received-\(index)", title: "Paper Lantern \(index)", albumTitle: "Night Ferry", artistName: "Mira Vale",
                 trackNumber: index + 1, duration: 200, fileFormat: .flac, filePath: "/Received/\(index).flac",
                 sourceID: TVLocalTransferSource.sourceID)
        }
    }

    /// 识字偶尔漏掉一两个字(「查看收到的音乐」读成「查看收到音乐」):同一行里按先后读到八成的字就算有这句。
    private func reads(_ phrase: String, in shown: String) -> Bool {
        shown.split(separator: "\n").contains { line in
            var rest = line[...]
            var found = 0
            for character in phrase {
                guard let index = rest.firstIndex(of: character) else { continue }
                found += 1
                rest = rest[rest.index(after: index)...]
            }
            return found * 5 >= phrase.count * 4
        }
    }

    private func shownText(in window: UIWindow, until text: String) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            try await Task.sleep(for: .milliseconds(400))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            let shown = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            if reads(text, in: shown) || ContinuousClock.now >= deadline {
                add(XCTAttachment(image: image))
                return shown
            }
        }
    }

    /// 收到的歌在主线程外读,与同步读的同一份(只有这个源、库内顺序);目录答不了是 nil,不是空。页面这时转圈、不说没有歌,
    /// 能答了自己接着读,歌就出来了。
    func testReceivedMusicWaitsForTheCatalogAndMatchesTheSynchronousRead() async throws {
        let received = receivedSongs(3)
        let fixture = try await makeFixture(songs: musicSongs(4) + received)
        defer { fixture.cleanup() }
        let library = fixture.library
        let scope = LibrarySongScope.source(TVLocalTransferSource.sourceID)
        let answered = await library.catalogScopedSongsOffTheMain(scope)
        XCTAssertEqual(answered?.map(\.id), received.map(\.id))
        XCTAssertEqual(answered, library.catalogScopedSongs(scope))
        let none = await library.catalogScopedSongsOffTheMain(.source("no-such-source"))
        XCTAssertEqual(none, [], "an empty source is an answer")

        let catalog = try XCTUnwrap(library.catalogHost)
        catalog.mirror.holdUnreadableForTesting(true)
        for _ in 0..<500 where catalog.revisions.isReadable { try await Task.sleep(for: .milliseconds(10)) }
        catalog.revisions.setReadable(true)
        let unanswered = await library.catalogScopedSongsOffTheMain(scope)
        XCTAssertNil(unanswered, "a catalogue that cannot answer is not an empty transfer")

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TVReceivedMusicView().environment(fixture.store)
            .environment(TVThemeState.shared).environment(TVAppearanceState()).preferredColorScheme(.dark))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let empty = TVTransferText.string("emptySelection")
        let title = TVTransferText.string("library")
        let waiting = try await shownText(in: window, until: title)
        XCTAssertTrue(reads(title, in: waiting), waiting)
        XCTAssertFalse(reads(empty, in: waiting) || reads("Paper Lantern", in: waiting), waiting)

        catalog.mirror.holdUnreadableForTesting(false)
        let shown = try await shownText(in: window, until: "Paper Lantern")
        XCTAssertTrue(reads("Paper Lantern", in: shown), shown)
        XCTAssertFalse(reads(empty, in: shown), shown)
        await library.stopCatalogMirror()
    }
}
#endif
