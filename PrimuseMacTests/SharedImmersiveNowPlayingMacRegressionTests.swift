#if os(macOS)
import CoreGraphics
import Foundation
import Metal
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class SharedImmersiveNowPlayingMacRegressionTests: XCTestCase {
    func testKineticPipelineWaitersAndShaderCompilationOnMac() throws {
        final class Token {}
        var waiters = ImmersiveKineticPipelineWaiters<ImmersiveKineticScene>()
        let token = Token()
        let id = ObjectIdentifier(token)

        XCTAssertTrue(waiters.registerPipelineWaiter(for: .neonDrive, requesterID: nil, ready: nil))
        var delivered = 0
        XCTAssertFalse(waiters.registerPipelineWaiter(for: .neonDrive, requesterID: id) { delivered += 1 })
        XCTAssertFalse(waiters.registerPipelineWaiter(for: .neonDrive, requesterID: id) { delivered += 1 })
        for callback in waiters.drainPipelineWaiters(for: .neonDrive) { callback() }
        XCTAssertEqual(delivered, 1)

        if let device = MTLCreateSystemDefaultDevice() {
            let library = try device.makeLibrary(source: ImmersiveKineticShaderSource.source, options: nil)
            XCTAssertNotNil(library.makeFunction(name: ImmersiveKineticShaderSource.fragmentFunction(for: .marbleDrop)))
        }
    }

    func testWatercolorFrameRateCapAndMarqueeRTLOffsetOnMac() throws {
        XCTAssertEqual(
            ImmersiveWatercolorTheaterScene<EmptyView>.resolvedFrameInterval(
                frameRate: .display, base: 1.0 / 30, isPlaying: true
            ),
            1.0 / 60,
            accuracy: 0.0001
        )
        XCTAssertEqual(MarqueeText.scrollOffset(distance: 140, progress: 0.5), -70)

        let size = CGSize(width: 80, height: 24)
        let view = Color.clear
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .leading) {
                HStack(spacing: 20) {
                    Rectangle().fill(Color.white).frame(width: 120, height: size.height)
                    Rectangle().fill(Color.white).frame(width: 120, height: size.height)
                }
                .fixedSize()
                .offset(x: MarqueeText.scrollOffset(distance: 140, progress: 1))
            }
            .clipped()
            .background(Color.black)
            .environment(\.layoutDirection, .rightToLeft)
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: cgImage.width * cgImage.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: cgImage.width, height: cgImage.height,
            bitsPerComponent: 8, bytesPerRow: cgImage.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        let bright = stride(from: 0, to: bytes.count, by: 4).filter {
            bytes[$0] > 200 && bytes[$0 + 1] > 200 && bytes[$0 + 2] > 200
        }.count
        XCTAssertGreaterThan(Double(bright) / Double(max(1, cgImage.width * cgImage.height)), 0.9)

        // SU-13: KaraokeStageView session lifecycle restarts cleanly on same song on macOS.
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let song = Song(id: "mac-k", title: "Track", duration: 180, fileFormat: .flac, filePath: "/k.flac", sourceID: "src")
        player.currentSong = song
        var session: KaraokeSession?
        KaraokeStageView.activateSession(&session, player: player)
        let first = try XCTUnwrap(session)
        XCTAssertTrue(first.isActive)
        KaraokeStageView.deactivateSession(&session)
        XCTAssertFalse(first.isActive)
        XCTAssertNil(session)
        KaraokeStageView.activateSession(&session, player: player)
        let second = try XCTUnwrap(session)
        XCTAssertTrue(second !== first)
        XCTAssertTrue(second.isActive)
        KaraokeStageView.deactivateSession(&session)
    }

    func testReplayGainPresentationAndSpectrogramCacheOnMac() async {
        @MainActor final class Counter { var value = 0 }
        let song = Song(
            id: "mac-rg", title: "Track", duration: 120, fileFormat: .flac, filePath: "/t.flac", sourceID: "src"
        )
        let info = ReplayGainPlaybackInfo(enabled: true)
        let presentation = ReplayGainAnalysisPresentation()
        let polls = Counter()
        await presentation.observe(
            song: song,
            info: info,
            isSceneActive: true,
            statusProvider: { _ in
                await MainActor.run { polls.value += 1 }
                return (.unavailable, 1)
            },
            waitForChange: { $0 + 1 },
            supportsAnalysis: { _ in false }
        )
        XCTAssertEqual(polls.value, 1)

        let cache = CoverFlowArtworkCache()
        XCTAssertGreaterThan(cache.totalCostLimit, 0)
    }
}
#endif
