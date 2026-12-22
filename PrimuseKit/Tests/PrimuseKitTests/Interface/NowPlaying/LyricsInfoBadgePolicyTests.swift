import Foundation
import Testing
@testable import PrimuseKit

@Suite("LyricsInfoBadgePolicy")
struct LyricsInfoBadgePolicyTests {
    @Test("模拟逐字优先于真逐字标签，文字稿或关闭来源开关时隐藏来源")
    func resolvesTimingAndSourceByMode() {
        let rawLines = [
            LyricLine(
                timestamp: 1.0,
                text: "甜言蜜语你说了一箩筐",
                syllables: [LyricSyllable(text: "甜", start: 1.0, end: 1.3)]
            ),
        ]
        let stamped = LyricsDocumentSource.server("emby").stamped(rawLines)

        let wordAndSource = LyricsInfoBadgeState.resolve(
            lines: stamped,
            usesSimulatedWordTiming: false,
            showsLyricsSource: true,
            isSpokenWord: false
        )
        #expect(wordAndSource == LyricsInfoBadgeState(timing: .wordLevel, source: .server(sourceType: "emby")))

        let simulated = LyricsInfoBadgeState.resolve(
            lines: stamped,
            usesSimulatedWordTiming: true,
            showsLyricsSource: true,
            isSpokenWord: false
        )
        #expect(simulated == LyricsInfoBadgeState(timing: .simulatedWord, source: .server(sourceType: "emby")))

        let sourceDisabled = LyricsInfoBadgeState.resolve(
            lines: stamped,
            usesSimulatedWordTiming: true,
            showsLyricsSource: false,
            isSpokenWord: false
        )
        #expect(sourceDisabled == LyricsInfoBadgeState(timing: .simulatedWord, source: nil))

        let spokenWord = LyricsInfoBadgeState.resolve(
            lines: stamped,
            hasWordLevelLyrics: false,
            usesSimulatedWordTiming: false,
            showsLyricsSource: true,
            isSpokenWord: true
        )
        #expect(spokenWord.isEmpty)
        #expect(
            LyricsInfoBadgeState.resolve(
                lines: [],
                usesSimulatedWordTiming: true,
                showsLyricsSource: true,
                isSpokenWord: false
            ).isEmpty
        )
    }

    @Test("切歌或唤醒令牌推进时浮现，静默到期后隐藏，交互按住或辅助功能开启时常驻")
    func visibilityTracksWakeTokensAndInteractionHold() {
        let badge = LyricsInfoBadgeState(timing: .simulatedWord, source: .server(sourceType: "emby"))

        #expect(
            LyricsInfoBadgeVisibilityPolicy.isVisible(
                badgeState: badge,
                isPinnedOpen: false,
                activeWakeToken: 1,
                dismissedWakeToken: nil
            )
        )
        #expect(
            !LyricsInfoBadgeVisibilityPolicy.isVisible(
                badgeState: badge,
                isPinnedOpen: false,
                activeWakeToken: 1,
                dismissedWakeToken: 1
            )
        )
        #expect(
            LyricsInfoBadgeVisibilityPolicy.isVisible(
                badgeState: badge,
                isPinnedOpen: false,
                activeWakeToken: 2,
                dismissedWakeToken: 1
            )
        )
        let pinned = LyricsInfoBadgeVisibilityPolicy.shouldStayPinnedOpen(
            isHoldingInteraction: true,
            assistiveTechnologyEnabled: false
        )
        #expect(
            LyricsInfoBadgeVisibilityPolicy.isVisible(
                badgeState: badge,
                isPinnedOpen: pinned,
                activeWakeToken: 2,
                dismissedWakeToken: 2
            )
        )
        #expect(
            !LyricsInfoBadgeVisibilityPolicy.isVisible(
                badgeState: .empty,
                isPinnedOpen: true,
                activeWakeToken: 3,
                dismissedWakeToken: nil
            )
        )
    }

    @Test("鼠标微小抖动或停放不唤醒，有效移动与顶栏遮罩让位按阈值生效")
    func pointerWakeAndTopClearance() {
        #expect(!LyricsInfoBadgeVisibilityPolicy.shouldWakeForPointerDelta(dx: 0.5, dy: 0.5))
        #expect(LyricsInfoBadgeVisibilityPolicy.shouldWakeForPointerDelta(dx: 2.0, dy: 0.0))
        #expect(LyricsInfoBadgeVisibilityPolicy.shouldWakeForPointerDelta(dx: 1.5, dy: 1.6))

        #expect(
            LyricsInfoBadgeVisibilityPolicy.topClearHeight(
                hasVisibleBadges: false,
                hasVisibleControls: false,
                reservedRowHeight: 36
            ) == 0
        )
        #expect(
            LyricsInfoBadgeVisibilityPolicy.topClearHeight(
                hasVisibleBadges: true,
                hasVisibleControls: false,
                reservedRowHeight: 36
            ) == 36
        )
        #expect(
            LyricsInfoBadgeVisibilityPolicy.topClearHeight(
                hasVisibleBadges: false,
                hasVisibleControls: true,
                reservedRowHeight: 36
            ) == 36
        )
    }
}
