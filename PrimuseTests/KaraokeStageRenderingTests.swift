import CoreGraphics
import SwiftUI
import XCTest
import PrimuseKit
@testable import Primuse

/// 卡拉 OK 歌词舞台在空快照时什么也不画。单独成类(原在 `PlayerLyricsColorPreferencesTests`,那个文件在大小基线上)。
final class KaraokeStageRenderingTests: XCTestCase {
    @MainActor
    func testKaraokeEmptySnapshotRendersAfterStageWasCreated() throws {
        let stage = KaraokeLyricsStage(snapshot: KaraokeLyricsSnapshot(), part: .all, time: 11, isPlaying: false)
        let renderer = ImageRenderer(content: stage.frame(width: 360, height: 240))
        renderer.scale = 1
        // 画进测试自己清零的位图,不用 `uiImage`:整套测试里那条路返回的图会带着同尺寸的上一次渲染留下的像素
        // (单独跑、只和前一条一起跑都是 0,整类一起跑就不是),量不出这个舞台自己画了什么。
        let width = 360
        let height = 240
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var rendered = false
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            renderer.render { _, draw in
                draw(context)
                rendered = true
            }
        }
        XCTAssertTrue(rendered, "the empty stage still renders")
        let coverage = stride(from: 3, to: bytes.count, by: 4).reduce(0.0) { $0 + Double(bytes[$1]) }
        XCTAssertEqual(coverage, 0, "an empty snapshot draws nothing")
    }
}
