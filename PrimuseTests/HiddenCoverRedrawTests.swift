import ImageIO
import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

@MainActor @Observable
private final class HiddenCoverPages {
    var tab = 0
    var path: [Int] = []
}

/// 页面藏到别的标签、下一页后面以后，上面的封面各释放一次就安静下来，不许一直重画
/// （PM-DJWBYT：放着有声书退到后台，藏着的资料库页占满处理器，48 秒后被系统结束）。
@MainActor
final class HiddenCoverRedrawTests: XCTestCase {
    private static let covers = 18

    private enum Hiding: CaseIterable { case tab, push }

    private struct Pages<Cover: View>: View {
        @Bindable var pages: HiddenCoverPages
        let inList: Bool
        let cover: (Int) -> Cover

        var body: some View {
            TabView(selection: $pages.tab) {
                Tab("a", systemImage: "book", value: 0) {
                    NavigationStack(path: $pages.path) {
                        rows.navigationDestination(for: Int.self) { _ in Color.clear }
                    }
                }
                Tab("b", systemImage: "gear", value: 1) { Color.clear }
            }
        }

        @ViewBuilder private var rows: some View {
            if inList {
                List { ForEach(0..<6, id: \.self) { row($0) } }
            } else {
                ScrollView { LazyVStack(spacing: 10) { ForEach(0..<6, id: \.self) { row($0) } } }
            }
        }

        private func row(_ row: Int) -> some View {
            HStack(spacing: -10) {
                ForEach(0..<3, id: \.self) { column in
                    cover(row * 3 + column).overlay { RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(0.1)) }
                }
            }
            .frame(minHeight: 72)
        }
    }

    private struct Outcome {
        let whileHiding: Int
        let whileHidden: Int
        let afterReturning: Int
        let busy: Double
    }

    /// 藏起来、停一会儿、再回来，三段里各释放了几次封面；`busy` 是藏着的那一秒里主线程的处理器时间(毫秒)。
    private func hide<Cover: View>(
        _ name: String, by hiding: Hiding = .tab, inList: Bool = false, @ViewBuilder cover: @escaping (Int) -> Cover
    ) async throws -> Outcome {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = MusicLibrary(storageDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let pages = HiddenCoverPages()
        window.rootViewController = UIHostingController(
            rootView: Pages(pages: pages, inList: inList, cover: cover)
                .environment(library)
                .environment(SourceManager(sourcesProvider: { [] }))
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }
        func releases(during seconds: Double) async throws -> Int {
            let before = ReleaseAfterLayout.releasesForTesting
            try await Task.sleep(for: .seconds(seconds))
            return ReleaseAfterLayout.releasesForTesting - before
        }
        _ = try await releases(during: 0.9)
        switch hiding {
        case .tab: pages.tab = 1
        case .push: pages.path = [1]
        }
        let whileHiding = try await releases(during: 1.2)
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let whileHidden = try await releases(during: 1)
        let busy = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000
        pages.tab = 0
        pages.path = []
        _ = try await releases(during: 0.6)
        let afterReturning = try await releases(during: 0.8)
        print("HIDDEN| \(name) \(hiding) list=\(inList) hiding=\(whileHiding) hidden=\(whileHidden) returned=\(afterReturning) busyMs=\(Int(busy))")
        return Outcome(whileHiding: whileHiding, whileHidden: whileHidden, afterReturning: afterReturning, busy: busy)
    }

    /// `layers`：一张卡片里叠着几层各管各的封面。
    private func assertSettles(_ outcome: Outcome, _ name: String, layers: Int = 1, line: UInt = #line) {
        XCTAssertLessThanOrEqual(outcome.whileHiding, Self.covers * layers, "\(name): each cover is released once", line: line)
        XCTAssertEqual(outcome.whileHidden, 0, "\(name): a page nobody sees keeps rebuilding its covers", line: line)
        XCTAssertEqual(outcome.afterReturning, 0, "\(name): the page keeps rebuilding its covers after it came back", line: line)
        XCTAssertLessThan(outcome.busy, 300, "\(name): the main thread stays busy behind another page", line: line)
    }

    private func songWithoutCover(_ index: Int) -> CachedArtworkView {
        CachedArtworkView(coverRef: nil, songID: "no-cover-\(index)", size: 36, cornerRadius: 7, sourceID: "source",
                          filePath: "/music/\(index).mp3", fileFormat: .mp3)
    }

    func testSongsWithoutACoverSettleHoweverThePageIsHidden() async throws {
        for hiding in Hiding.allCases {
            for inList in [false, true] {
                let outcome = try await hide("song without a cover", by: hiding, inList: inList) { self.songWithoutCover($0) }
                assertSettles(outcome, "song without a cover, \(hiding), list \(inList)")
            }
        }
    }

    func testOtherCoversSettleBehindAnotherTab() async throws {
        assertSettles(try await hide("unreadable cover") {
            CachedArtworkView(coverRef: "/music/\($0)/cover.jpg", songID: "unreadable-\($0)", size: 36, cornerRadius: 7,
                              sourceID: "source", filePath: "/music/\($0).mp3", fileFormat: .mp3)
        }, "unreadable cover")
        assertSettles(try await hide("album") {
            CachedArtworkView(albumID: "album-\($0)", albumTitle: "Album \($0)", artistName: "Artist", size: 36, cornerRadius: 7)
        }, "album")
        assertSettles(try await hide("artist") {
            CachedArtworkView(artistID: "artist-\($0)", artistName: "Artist \($0)", size: 36, cornerRadius: 7)
        }, "artist")
        assertSettles(try await hide("album card") {
            AlbumArtworkView(album: Album(id: "card-\($0)", title: "Album \($0)", artistName: "Artist"), size: 36)
        }, "album card", layers: 2)
        assertSettles(try await hide("artist card") {
            ArtistArtworkView(artist: Artist(id: "card-\($0)", name: "Artist \($0)"), size: 36)
        }, "artist card", layers: 3)
    }

    func testAnAnimatedCoverSettlesBehindAnotherTab() async throws {
        let gif = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(gif, UTType.gif.identifier as CFString, 2, nil))
        for gray in [0.2, 0.8] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let data = gif as Data
        let outcome = try await hide("animated upload") { _ in
            UploadedArtworkAnimation(previewData: data, presentationRole: .animatedHero) { Color.gray }
                .frame(width: 36, height: 36)
        }
        XCTAssertLessThan(outcome.busy, 300, "the main thread stays busy behind another page")
    }
}
