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

    func testSingAlongDockClampsAtSafeEdgesAndRestoresItsHeightAfterRotation() {
        let safe = EdgeInsets(top: 54, leading: 12, bottom: 34, trailing: 0)
        let bounds = SingAlongDockPosition(size: CGSize(width: 390, height: 844), insets: safe, rtl: false)
        let dragged = bounds.center(rightSide: true, fraction: 0.5, drag: CGSize(width: -300, height: 58))
        let snap = bounds.snapped(dragged)
        XCTAssertFalse(snap.rightSide)
        let docked = bounds.center(rightSide: snap.rightSide, fraction: snap.fraction, drag: .zero)
        XCTAssertEqual(docked.x, 35)
        XCTAssertEqual(docked.y, dragged.y, accuracy: 0.001)
        let rotated = SingAlongDockPosition(size: CGSize(width: 844, height: 390), insets: safe, rtl: true)
        let moved = rotated.center(rightSide: false, fraction: snap.fraction, drag: .zero)
        XCTAssertEqual(rotated.snapped(moved).fraction, snap.fraction, accuracy: 0.001)
        let limit = rotated.center(rightSide: false, fraction: 0, drag: CGSize(width: 2_000, height: 2_000))
        XCTAssertEqual(limit.x, 844 - 12 - 23)
        XCTAssertLessThanOrEqual(limit.y + 61, 390 - safe.bottom)
    }

    @MainActor
    func testMixerEntryAlwaysPresentsAndOnlyEnablesWithoutANewDownload() {
        let dock = SingAlongDockPresentation()
        dock.present()
        XCTAssertTrue(dock.expanded)
        let firstOpening = dock.opening
        dock.present()
        XCTAssertGreaterThan(dock.opening, firstOpening)
        dock.dismiss()
        XCTAssertFalse(dock.expanded)
        typealias Dock = SingAlongDockPresentation
        XCTAssertEqual(Dock.action(enabled: false, model: .ready, availability: .available, phase: .off), .enable)
        XCTAssertEqual(Dock.action(enabled: true, model: .ready, availability: .available, phase: .active), .none)
        XCTAssertEqual(Dock.action(enabled: false, model: .notDownloaded, availability: .available, phase: .off), .download)
        XCTAssertEqual(Dock.action(enabled: false, model: .ready, availability: .highFidelityOutput, phase: .off), .effectsOutput)
        XCTAssertEqual(Dock.action(enabled: false, model: .ready, availability: .casting, phase: .off), .unavailable(.casting))
        XCTAssertEqual(Dock.action(enabled: true, model: .ready, availability: .available, phase: .songFailed), .retry)
        for preset in KaraokeSingAlongLevel.allCases {
            let legacyMix = KaraokeSingAlongMix(stored: nil, legacy: preset.rawValue)
            let summary = KaraokeSingAlongText.mixTitle(legacyMix)
            XCTAssertTrue(summary.contains(legacyMix.vocal.formatted(.percent.precision(.fractionLength(0)))))
            XCTAssertTrue(summary.contains(legacyMix.backing.formatted(.percent.precision(.fractionLength(0)))))
        }
    }

    @MainActor
    func testSingAlongMixerFitsNarrowPlayerAndLeavesTransportClear() throws {
        let cases: [(Bool, SingAlongDockPresentation.Action, String)] = [
            (false, .none, "Handle"), (true, .none, "Mixer"), (true, .download, "Download"),
            (true, .effectsOutput, "Output"), (true, .retry, "Retry")
        ]
        for (opened, action, name) in cases {
            let dock = SingAlongDockPresentation()
            if opened { dock.present() }
            let enabled = action == .none || action == .retry
            let size = CGSize(width: 320, height: 568)
            let panel = SingAlongDockPanel(
                size: size, insets: .init(), dock: dock, mix: .init(vocal: 0.32, backing: 0.85),
                phase: action == .retry ? .songFailed : enabled ? .active : .off, enabled: enabled,
                action: action, change: { _ in }, performAction: {}, turnOff: {}
            )
            let renderer = ImageRenderer(content: panel
                .frame(width: size.width, height: size.height)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .environment(\.dynamicTypeSize, opened ? .accessibility1 : .large)
                .environment(\.colorScheme, opened ? .light : .dark))
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.uiImage)
            let cg = try XCTUnwrap(image.cgImage)
            let width = cg.width, height = cg.height
            var bytes = [UInt8](repeating: 0, count: width * height)
            let space = CGColorSpaceCreateDeviceGray()
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height,
                                                       bitsPerComponent: 8, bytesPerRow: width, space: space,
                                                       bitmapInfo: CGImageAlphaInfo.none.rawValue))
                context.draw(cg, in: CGRect(origin: .zero, size: size))
            }
            let lit = bytes.filter { $0 > 120 }.count
            XCTAssertGreaterThan(lit, opened ? 300 : 20)
            XCTAssertFalse(bytes.suffix(85 * width).contains { $0 > 120 })
            let attachment = XCTAttachment(image: image)
            attachment.name = "SingAlong-" + name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testQuickSingHUDAndTakeReviewCardRenderLiquidGlassStates() throws {
        let liveHUD = SingAlongLiveSingingHUD(
            phase: .singing(isLocked: true, willLockOnRelease: false),
            elapsedSeconds: 14,
            liveScore: 93,
            isVoiceDetected: true,
            isOnPitch: true,
            onLock: {},
            onCancel: {},
            onFinish: {}
        )
        let hudRenderer = ImageRenderer(content: liveHUD.padding(16).frame(width: 360, height: 140))
        hudRenderer.scale = 1
        XCTAssertNotNil(hudRenderer.uiImage)

        let take = KaraokeQuickSingController.Take(
            id: UUID(),
            songID: "song-1",
            songTitle: "晚风",
            artistName: "陈试声",
            songStartTime: 42,
            duration: 18,
            scoreResult: .init(score: 92, grade: .s, isPitchJudged: true, voicedFrames: 180),
            recordingURL: URL(fileURLWithPath: "/tmp/quicksing-test.m4a")
        )
        let reviewCard = SingAlongTakeReviewCard(
            take: take,
            isPreviewPlaying: true,
            previewProgress: 0.45,
            onTogglePreview: {},
            onSingAgain: {},
            onDelete: {},
            onDismiss: {}
        )
        let cardRenderer = ImageRenderer(content: reviewCard.padding(16).frame(width: 360, height: 220))
        cardRenderer.scale = 1
        XCTAssertNotNil(cardRenderer.uiImage)
    }
}
