import Foundation
import Testing
@testable import PrimuseKit

@Suite("Playlist List Display Mode and Duration Formatting")
struct PlaylistListDisplayModeTests {
    @Test("Resolves stored display mode with safe fallback to list")
    func resolvesDisplayMode() {
        #expect(PlaylistListDisplayMode.resolved("covers") == .covers)
        #expect(PlaylistListDisplayMode.resolved("list") == .list)
        #expect(PlaylistListDisplayMode.resolved("invalid") == .list)
        #expect(PlaylistListDisplayMode.resolved(nil) == .list)
    }

    @Test("Formats playlist aggregate durations cleanly")
    func formatsTotalDuration() {
        #expect(PlaylistListDisplayMode.formattedTotalDuration(0) == nil)
        #expect(PlaylistListDisplayMode.formattedTotalDuration(-5) == nil)
        #expect(PlaylistListDisplayMode.formattedTotalDuration(35) == "1m")
        #expect(PlaylistListDisplayMode.formattedTotalDuration(42 * 60) == "42m")
        #expect(PlaylistListDisplayMode.formattedTotalDuration(60 * 60) == "1h")
        #expect(PlaylistListDisplayMode.formattedTotalDuration(78 * 60) == "1h 18m")
    }
}
