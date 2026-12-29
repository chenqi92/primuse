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

    @Test("Portrait phone widths always resolve to 3 columns without overflowing available width")
    func portraitPhonesUseThreeColumns() {
        let padding = 16.0
        let spacing = 12.0
        for phoneWidth in [320.0, 375.0, 390.0, 393.0, 402.0, 430.0, 440.0] {
            let layout = PlaylistListDisplayMode.coversGridLayout(
                availableWidth: phoneWidth,
                horizontalPadding: padding,
                spacing: spacing
            )
            #expect(layout.columns == 3, "Expected 3 columns for width \(phoneWidth)")
            let occupiedWidth = layout.cellWidth * Double(layout.columns)
                + spacing * Double(layout.columns - 1)
                + padding * 2
            #expect(occupiedWidth <= phoneWidth)
            #expect(layout.cellWidth >= 88)
        }
    }

    @Test("Wider landscape and iPad canvases scale column count smoothly above 3")
    func widerCanvasesScaleColumns() {
        let splitLayout = PlaylistListDisplayMode.coversGridLayout(availableWidth: 620)
        let padPortrait = PlaylistListDisplayMode.coversGridLayout(availableWidth: 768)
        let padLandscape = PlaylistListDisplayMode.coversGridLayout(availableWidth: 1024)
        let zeroWidth = PlaylistListDisplayMode.coversGridLayout(availableWidth: 0)

        #expect(splitLayout.columns == 4)
        #expect(padPortrait.columns == 5)
        #expect(padLandscape.columns == 6)
        #expect(zeroWidth.columns == 3)
    }
}
