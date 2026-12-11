import Foundation
import Testing
@testable import PrimuseKit

@Suite("Realtime visualizer feed")
struct RealtimeVisualizerFeedPolicyTests {
    @Test("Songs Primuse decodes itself are tapped on the running audio graph")
    func ownGraph() {
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: true, engineIsRunning: true, hasLocalAsset: false) == .engineTap)
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: true, engineIsRunning: false, hasLocalAsset: false) == .none)
    }

    @Test("A system Music library song read from its file, even while the idle audio graph is still running")
    func systemPlayerSongsReadTheirFile() {
        // The previous song played through Primuse's graph, which keeps running across a song change
        // with only silence in it: tapping it would draw a flat spectrum with no explanation.
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: false, engineIsRunning: true, hasLocalAsset: true) == .assetFeed)
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: false, engineIsRunning: false, hasLocalAsset: true) == .assetFeed)
    }

    @Test("Cloud or DRM songs played by the system have no feed, so the stage can say so")
    func noFeedForProtectedSongs() {
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: false, engineIsRunning: true, hasLocalAsset: false) == .none)
        #expect(RealtimeVisualizerFeedPolicy.source(engineOwnsAudio: false, engineIsRunning: false, hasLocalAsset: false) == .none)
    }
}
