import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 长按歌曲行时浮起来的卡片:系统把它放进另一个宿主画,那里没有页面给的模型,缺了就闪退;底色要不透明。
@MainActor
final class SongRowMenuPreviewTests: XCTestCase {
    func testThePreviewDrawsOnItsOwnWithAnOpaqueBackground() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MenuPreview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let song = Song(id: "s", title: "Harbour Lights", albumTitle: "Paper Boats", artistName: "The Placeholders",
                        fileFormat: .flac, filePath: "/s.flac", sourceID: "source")
        let preview = SongRowMenuPreview(song: song, artistName: "The Placeholders", containerWidth: 390,
                                         library: MusicLibrary(storageDirectory: directory),
                                         sourceManager: AppServices.shared.sourceManager)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: preview)
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()

        let renderer = ImageRenderer(content: preview)
        renderer.isOpaque = false
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, 342)
        XCTAssertGreaterThan(image.height, 60)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -CGFloat(image.width - 3), y: -3, width: CGFloat(image.width), height: CGFloat(image.height)))
        XCTAssertEqual(pixel[3], 255, "The rows underneath must not show through")
    }

    func testTheWidthFollowsTheListWithinLimits() {
        XCTAssertEqual(SongRowMenuPreview.width(in: 390), 342)
        XCTAssertEqual(SongRowMenuPreview.width(in: 1200), 420)
        XCTAssertEqual(SongRowMenuPreview.width(in: 200), 240)
        XCTAssertEqual(SongRowMenuPreview.width(in: nil), 320)
        XCTAssertEqual(SongRowMenuPreview.width(in: .nan), 320)
    }
}
