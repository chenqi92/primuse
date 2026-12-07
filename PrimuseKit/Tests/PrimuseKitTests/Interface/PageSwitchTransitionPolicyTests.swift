import Testing
@testable import PrimuseKit

@Suite("Page switch transitions")
struct PageSwitchTransitionPolicyTests {
    private let bar: [ListeningSpace] = [.music, .podcast, .radio, .spokenWord]

    @Test("Overview sits before the chips, chips follow the bar order, hidden faces have no place")
    func positions() {
        #expect(HomeFaceSwitchTransitionPolicy.position(of: nil, in: bar) == 0)
        #expect(HomeFaceSwitchTransitionPolicy.position(of: .music, in: bar) == 1)
        #expect(HomeFaceSwitchTransitionPolicy.position(of: .spokenWord, in: bar) == 4)
        #expect(HomeFaceSwitchTransitionPolicy.position(of: .ambient, in: bar) == nil)
    }

    @Test("A face later in the bar enters from the trailing side, an earlier one from the leading side")
    func entrySides() {
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .music, to: .radio, in: bar, isRightToLeft: false) == 1)
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .radio, to: .music, in: bar, isRightToLeft: false) == -1)
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .music, to: nil, in: bar, isRightToLeft: false) == -1)
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: nil, to: .spokenWord, in: bar, isRightToLeft: false) == 1)
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .music, to: .radio, in: bar, isRightToLeft: true) == -1)
    }

    @Test("No direction when a face is not on the bar or nothing changes: the switch only fades")
    func noDirection() {
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .ambient, to: .music, in: bar, isRightToLeft: false) == nil)
        #expect(HomeFaceSwitchTransitionPolicy.entrySide(from: .music, to: .music, in: bar, isRightToLeft: false) == nil)
    }

    @Test("Tab switches fade through except into or out of the search tab, which the system animates")
    func tabSwitches() {
        #expect(TabSwitchTransitionPolicy.animates(from: 0, to: 1))
        #expect(TabSwitchTransitionPolicy.animates(from: 3, to: 0))
        #expect(!TabSwitchTransitionPolicy.animates(from: 0, to: 0))
        #expect(!TabSwitchTransitionPolicy.animates(from: 0, to: 2))
        #expect(!TabSwitchTransitionPolicy.animates(from: 2, to: 1))
        #expect(TabSwitchTransitionPolicy.startScale(reduceMotion: true) == 1)
        #expect(TabSwitchTransitionPolicy.startScale(reduceMotion: false) < 1)
    }
}
