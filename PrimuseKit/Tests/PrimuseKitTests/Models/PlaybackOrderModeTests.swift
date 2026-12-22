import Testing
@testable import PrimuseKit

@Suite("Playback order mode")
struct PlaybackOrderModeTests {
    @Test func readsTheTwoSwitchesAsOneMode() {
        #expect(PlaybackOrderMode(shuffleEnabled: false, repeatMode: .off) == .sequential)
        #expect(PlaybackOrderMode(shuffleEnabled: false, repeatMode: .all) == .repeatAll)
        #expect(PlaybackOrderMode(shuffleEnabled: false, repeatMode: .one) == .repeatOne)
        #expect(PlaybackOrderMode(shuffleEnabled: true, repeatMode: .off) == .shuffle)
        #expect(PlaybackOrderMode(shuffleEnabled: true, repeatMode: .all) == .shuffle)
        // 单曲循环决定实际播什么,随机开着也算单曲循环。
        #expect(PlaybackOrderMode(shuffleEnabled: true, repeatMode: .one) == .repeatOne)
    }

    @Test func tappingCyclesThroughAllFourAndSkipsShuffleWhenItCannotOpen() {
        #expect(PlaybackOrderMode.sequential.next(allowsShuffle: true) == .repeatAll)
        #expect(PlaybackOrderMode.repeatAll.next(allowsShuffle: true) == .repeatOne)
        #expect(PlaybackOrderMode.repeatOne.next(allowsShuffle: true) == .shuffle)
        #expect(PlaybackOrderMode.shuffle.next(allowsShuffle: true) == .sequential)
        #expect(PlaybackOrderMode.repeatOne.next(allowsShuffle: false) == .sequential)
        #expect(PlaybackOrderMode.shuffle.next(allowsShuffle: false) == .sequential)
    }

    @Test func eachModeWritesBothSwitchesAndEveryTapLandsOnTheNextMode() {
        #expect(PlaybackOrderMode.sequential.settings(from: .all) == (false, .off))
        #expect(PlaybackOrderMode.repeatAll.settings(from: .off) == (false, .all))
        #expect(PlaybackOrderMode.repeatOne.settings(from: .all) == (false, .one))
        // 从单曲循环进随机:改成列表循环,随机播完一轮接着来,不会停在一首上。
        #expect(PlaybackOrderMode.shuffle.settings(from: .one) == (true, .all))
        #expect(PlaybackOrderMode.shuffle.settings(from: .off) == (true, .off))

        var shuffle = false
        var repeatMode = RepeatMode.off
        var visited: [PlaybackOrderMode] = []
        for _ in 0..<8 {
            let next = PlaybackOrderMode(shuffleEnabled: shuffle, repeatMode: repeatMode).next(allowsShuffle: true)
            (shuffle, repeatMode) = next.settings(from: repeatMode)
            #expect(PlaybackOrderMode(shuffleEnabled: shuffle, repeatMode: repeatMode) == next)
            visited.append(next)
        }
        #expect(visited == [.repeatAll, .repeatOne, .shuffle, .sequential, .repeatAll, .repeatOne, .shuffle, .sequential])
    }
}

@Suite("播放页合并播放方式键")
struct PlaybackModeCycleTests {
    @Test func legacyOrInvalidPreferencesKeepTheOriginalCycle() {
        for stored in ["", "repeatOne", "shuffle,shuffle", "sequential,repeatOne,unknown"] {
            let cycle = PlaybackModeCycle(rawValue: stored) ?? PlaybackModeCycle()
            for current in PlaybackOrderMode.allCases {
                for allowsShuffle in [false, true] {
                    #expect(cycle.next(after: current, allowsShuffle: allowsShuffle) == current.next(allowsShuffle: allowsShuffle))
                }
            }
        }
    }

    @Test func customCycleSurvivesReloadAndSkipsUnavailableShuffle() throws {
        var cycle = PlaybackModeCycle()
        cycle.setEnabled(false, for: .repeatAll)
        let restored = try #require(PlaybackModeCycle(rawValue: cycle.rawValue))
        #expect(restored.modes == [.sequential, .repeatOne, .shuffle])
        #expect(restored.next(after: .sequential, allowsShuffle: true) == .repeatOne)
        #expect(restored.next(after: .repeatOne, allowsShuffle: true) == .shuffle)
        #expect(restored.next(after: .shuffle, allowsShuffle: true) == .sequential)
        #expect(restored.next(after: .repeatOne, allowsShuffle: false) == .sequential)
        // 其他入口选到未勾选的列表循环后，点一下仍能回到常用方式。
        #expect(restored.next(after: .repeatAll, allowsShuffle: true) == .repeatOne)
        cycle.setEnabled(true, for: .repeatAll)
        #expect(cycle == PlaybackModeCycle())
    }

    @Test func editingKeepsTwoChoicesAndNeverEnablesShuffleForOneSong() {
        var cycle = PlaybackModeCycle()
        cycle.setEnabled(false, for: .sequential)
        cycle.setEnabled(false, for: .repeatAll)
        #expect(!cycle.canToggle(.repeatOne))
        #expect(cycle.canToggle(.sequential))
        cycle.setEnabled(false, for: .repeatOne)
        #expect(cycle.next(after: .repeatOne, allowsShuffle: false) == .repeatOne)
        #expect(cycle.next(after: .repeatOne, allowsShuffle: true) == .shuffle)
        cycle.setEnabled(true, for: .sequential)
        #expect(cycle.next(after: .repeatOne, allowsShuffle: false) == .sequential)
    }

    @Test func onlyEffectiveShuffleOpensPreferencesDirectly() {
        let cycle = PlaybackModeCycle()
        for behavior in RepeatBehavior.allCases {
            #expect(cycle.menu(shuffleEnabled: false, behavior: behavior, abRepeatTakesOver: false) == .allModes)
            #expect(cycle.menu(shuffleEnabled: true, behavior: behavior, abRepeatTakesOver: true) == .allModes)
            let menu = cycle.menu(shuffleEnabled: true, behavior: behavior, abRepeatTakesOver: false)
            #expect(menu == (behavior == .off || behavior == .all ? .shufflePreferences : .allModes))
        }
    }

    @Test func customMenuKeepsExternalAndSpecialModesAccessible() {
        var cycle = PlaybackModeCycle()
        cycle.setEnabled(false, for: .repeatAll)
        #expect(cycle.menu(shuffleEnabled: false, behavior: .off, abRepeatTakesOver: false) == .selectedModes)
        #expect(cycle.menu(shuffleEnabled: true, behavior: .one, abRepeatTakesOver: false) == .selectedModes)
        #expect(cycle.menu(shuffleEnabled: false, behavior: .all, abRepeatTakesOver: false) == .allModes)
        #expect(cycle.menu(shuffleEnabled: true, behavior: .all, abRepeatTakesOver: false) == .shufflePreferences)
        #expect(cycle.menu(shuffleEnabled: true, behavior: .playOnce, abRepeatTakesOver: false) == .allModes)
        #expect(cycle.menu(shuffleEnabled: false, behavior: .one, abRepeatTakesOver: true) == .allModes)
    }
}

@Suite("Shuffle key")
struct ShuffleKeyStateTests {
    @Test("顺序、随机、只有一首各有图标，只有随机提亮")
    func eachStateHasItsOwnSymbol() {
        let sequential = ShuffleKeyState(shuffleEnabled: false, queueCount: 12)
        let shuffled = ShuffleKeyState(shuffleEnabled: true, queueCount: 12)
        let single = ShuffleKeyState(shuffleEnabled: false, queueCount: 1)
        #expect(sequential == .sequential && shuffled == .shuffled && single == .singleItem)
        #expect(Set([sequential.symbolName, shuffled.symbolName, single.symbolName]).count == 3)
        #expect(single.symbolName != PlaybackOrderMode.repeatOne.symbolName)
        #expect(shuffled.isActive && !sequential.isActive && !single.isActive)
    }

    @Test("随机开着时队列剩一首也仍显示随机；空队列按顺序显示")
    func shuffleWinsAndEmptyQueueIsSequential() {
        #expect(ShuffleKeyState(shuffleEnabled: true, queueCount: 1) == .shuffled)
        #expect(ShuffleKeyState(shuffleEnabled: false, queueCount: 0) == .sequential)
    }
}
