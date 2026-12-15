import Foundation
import Testing
@testable import PrimuseKit

@Suite struct SongRangeEditorPolicyTests {
    private let clip = SongPlaybackRange(start: 40, end: 70, isEnabled: true)

    private func action(
        _ target: TimeInterval,
        current: Bool = true,
        canStart: Bool = true,
        deferred: Bool = false,
        playRange: AppliedSongPlaybackRange? = nil
    ) -> SongRangeEditorPolicy.PreviewAction {
        SongRangeEditorPolicy.previewAction(
            target: target,
            isCurrentSong: current,
            canStartPlayback: canStart,
            seekIsDeferred: deferred,
            playRange: playRange
        )
    }

    @Test func previewStartsAtTheStartOrJustBeforeTheEnd() {
        #expect(SongRangeEditorPolicy.previewTarget(.start, of: clip) == 40)
        #expect(SongRangeEditorPolicy.previewTarget(.end, of: clip) == 65)
        // A stretch shorter than the lead-in previews its end from its start.
        let short = SongPlaybackRange(start: 40, end: 43, isEnabled: true)
        #expect(SongRangeEditorPolicy.previewTarget(.end, of: short) == 40)
    }

    @Test func thePlayingSongJumpsNowOrOnceItCan() {
        #expect(action(40) == .seek(40))
        #expect(action(40, deferred: true) == .waitThenSeek(40))
    }

    @Test func anotherSongIsStartedFirstOnlyWhenItIsMusic() {
        #expect(action(40, current: false) == .playThenSeek(40))
        #expect(action(40, current: false, canStart: false) == .unavailable)
        #expect(SongRangeEditorPolicy.offersPreview(isCurrentSong: true, canStartPlayback: false))
        #expect(SongRangeEditorPolicy.offersPreview(isCurrentSong: false, canStartPlayback: true))
        #expect(!SongRangeEditorPolicy.offersPreview(isCurrentSong: false, canStartPlayback: false))
    }

    @Test func aPlayRangeThatCannotReachTheTargetIsExplainedInsteadOfClamped() {
        let range = AppliedSongPlaybackRange(start: 60, end: 180, songDuration: 240)
        #expect(action(40, playRange: range) == .outsidePlayRange)
        #expect(action(180, playRange: range) == .outsidePlayRange)
        #expect(action(40, deferred: true, playRange: range) == .outsidePlayRange)
        #expect(action(60, playRange: range) == .seek(60))
        // A hair before the range start still lands on it.
        #expect(action(59.98, playRange: range) == .seek(59.98))
        #expect(action(120, deferred: true, playRange: range) == .waitThenSeek(120))
    }

    @Test func refusesTargetsThatAreNotTimes() {
        #expect(action(.nan) == .unavailable)
        #expect(action(-1) == .unavailable)
        #expect(action(.infinity, current: false) == .unavailable)
    }

    @Test func usesTheFirstLengthItKnows() {
        #expect(SongRangeEditorPolicy.editorDuration(stored: 200, measured: 210, playing: 220) == 200)
        #expect(SongRangeEditorPolicy.editorDuration(stored: 0, measured: 210, playing: 220) == 210)
        #expect(SongRangeEditorPolicy.editorDuration(stored: 0, measured: 0, playing: 220) == 220)
        #expect(SongRangeEditorPolicy.editorDuration(stored: 0, measured: 0, playing: nil) == 0)
        #expect(SongRangeEditorPolicy.editorDuration(stored: .nan, measured: .infinity, playing: -3) == 0)
    }
}
