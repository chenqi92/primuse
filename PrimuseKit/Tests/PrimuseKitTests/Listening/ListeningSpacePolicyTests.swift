import Foundation
import Testing
@testable import PrimuseKit

@Suite("Listening spaces")
struct ListeningSpacePolicyTests {
    @Test("Play history: podcast episodes and stations are not music, library books need the library")
    func historySpace() {
        let books: Set<String> = ["book-1"]
        #expect(ListeningHistorySpacePolicy.space(songID: "song-1", sourceID: "nas", spokenWordSongIDs: books) == .music)
        #expect(ListeningHistorySpacePolicy.space(songID: "book-1", sourceID: "nas", spokenWordSongIDs: books) == .spokenWord)
        #expect(ListeningHistorySpacePolicy.space(songID: "podcast:abc", sourceID: PodcastPlaybackSong.sourceID, spokenWordSongIDs: []) == .podcast)
        // 只认得出其中一个也算:老记录、换了来源 ID 的单集照样不进音乐。
        #expect(ListeningHistorySpacePolicy.space(songID: "podcast:abc", sourceID: "", spokenWordSongIDs: []) == .podcast)
        #expect(ListeningHistorySpacePolicy.space(songID: "x", sourceID: PodcastPlaybackSong.sourceID, spokenWordSongIDs: []) == .podcast)
        #expect(ListeningHistorySpacePolicy.space(songID: "radio:42", sourceID: RadioStation.playbackSourceID, spokenWordSongIDs: []) == .radio)
        // 服务端镜像的电台带的是音乐源的 ID。
        #expect(ListeningHistorySpacePolicy.space(songID: "radio:42", sourceID: "audio-station", spokenWordSongIDs: []) == .radio)
        #expect(ListeningHistorySpacePolicy.space(songID: "podcast:abc", sourceID: "", spokenWordSongIDs: ["podcast:abc"]) == .podcast)
    }

    @Test("Sleep options follow what can end")
    func sleepOptions() {
        #expect(SleepTimerOptionPolicy.options(for: .radio, hasChapters: false)
            == [.minutes(15), .minutes(30), .minutes(60), .minutes(90)])
        #expect(SleepTimerOptionPolicy.options(for: .music, hasChapters: true).last == .endOfTrack)
        let book = SleepTimerOptionPolicy.options(for: .spokenWord, hasChapters: true)
        #expect(book.contains(.endOfChapter))
        #expect(book.last == .endOfBook)
        #expect(!SleepTimerOptionPolicy.options(for: .spokenWord, hasChapters: false).contains(.endOfChapter))
    }

    @Test("The fade is silent at zero, full before it starts, and monotonic")
    func fade() {
        #expect(SleepFadePolicy.volume(remaining: 120) == 1)
        #expect(SleepFadePolicy.volume(remaining: 30) == 1)
        #expect(SleepFadePolicy.volume(remaining: 0) == 0)
        #expect(SleepFadePolicy.volume(remaining: -3) == 0)
        var last: Float = 1
        for second in stride(from: 29.0, through: 0, by: -1) {
            let volume = SleepFadePolicy.volume(remaining: second)
            #expect(volume <= last)
            last = volume
        }
    }

    @Test("The sleep timer's fade level reaches the ambient mix clamped; a missing level is ignored")
    func sleepTimerSignalLevel() {
        func level(_ value: Any?) -> Float? {
            let userInfo: [AnyHashable: Any]? = value.map { [SleepTimerSignal.levelKey: $0] }
            return SleepTimerSignal.level(in: Notification(name: SleepTimerSignal.fade, object: nil, userInfo: userInfo))
        }
        #expect(level(Float(0.25)) == 0.25)
        #expect(level(Double(0.5)) == 0.5)
        #expect(level(Float(1.7)) == 1)
        #expect(level(Float(-0.2)) == 0)
        #expect(level(Float.nan) == nil)
        #expect(level("loud") == nil)
        #expect(level(nil) == nil)
        #expect(SleepTimerSignal.fade != SleepTimerSignal.ranOut)
    }

    @Test("Resume cards: newest first, one per space, not the one playing, not stale")
    func resumeCards() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let cards = ListeningResumePolicy.cards(
            from: [
                .init(space: .music, lastListenedAt: now.addingTimeInterval(-600)),
                .init(space: .spokenWord, lastListenedAt: now.addingTimeInterval(-60)),
                .init(space: .radio, lastListenedAt: now.addingTimeInterval(-40 * 86_400)),
                .init(space: .music, lastListenedAt: now.addingTimeInterval(-7_200)),
            ],
            playingSpace: nil,
            now: now
        )
        #expect(cards.map(\.space) == [.spokenWord, .music])
        #expect(cards.last?.lastListenedAt == now.addingTimeInterval(-600))

        let whilePlayingBook = ListeningResumePolicy.cards(
            from: [
                .init(space: .music, lastListenedAt: now),
                .init(space: .spokenWord, lastListenedAt: now),
            ],
            playingSpace: .spokenWord,
            now: now
        )
        #expect(whilePlayingBook.map(\.space) == [.music])
    }
}

@Suite("Listening-space nudges")
struct ListeningSpaceNudgeTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test("Back to music: only near the end of the last item, with music set aside")
    func backToMusic() {
        var context = SmartNudgeContext(
            songID: "book-last",
            progress: 0.9,
            isLastInQueue: true,
            isSpokenWord: true,
            hasRememberedMusic: true
        )
        #expect(SmartNudgePolicy.nudge(for: context, history: .init(), now: now) == .backToMusic)
        context.hasRememberedMusic = false
        #expect(SmartNudgePolicy.nudge(for: context, history: .init(), now: now) == nil)
        context.hasRememberedMusic = true
        context.progress = 0.4
        #expect(SmartNudgePolicy.nudge(for: context, history: .init(), now: now) == nil)
        context.progress = 0.9
        context.isLastInQueue = false
        #expect(SmartNudgePolicy.nudge(for: context, history: .init(), now: now) == nil)
    }

    @Test("Untagged long files are asked about; tagged or short ones are not")
    func classify() {
        #expect(SmartNudgePolicy.isLongUntagged(duration: 45 * 60, albumTitle: nil, artistName: " "))
        #expect(!SmartNudgePolicy.isLongUntagged(duration: 45 * 60, albumTitle: "Album", artistName: nil))
        #expect(!SmartNudgePolicy.isLongUntagged(duration: 5 * 60, albumTitle: nil, artistName: nil))
        let context = SmartNudgeContext(songID: "long", progress: 0.1, isLongUntagged: true)
        #expect(SmartNudgePolicy.nudge(for: context, history: .init(), now: now) == .classifyAsSpokenWord)
        let spoken = SmartNudgeContext(songID: "long", progress: 0.1, isSpokenWord: true, isLongUntagged: true)
        #expect(SmartNudgePolicy.nudge(for: spoken, history: .init(), now: now) == nil)
    }
}

@Suite("Shuffle and repeat per listening space")
struct ListeningPlayModeLedgerTests {
    private let shuffledLoop = ListeningPlayMode(shuffleEnabled: true, repeatMode: .all)

    @Test("A book opened after shuffled, looping music plays in order, once")
    func bookStartsInOrder() {
        var ledger = ListeningPlayModeLedger()
        #expect(ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop) == .inOrder)
        #expect(ledger.activeSpace == .spokenWord)
        #expect(ledger.parkedMusicMode == shuffledLoop)
    }

    @Test("Music gets its own switches back when a music queue replaces the book")
    func musicRestored() {
        var ledger = ListeningPlayModeLedger()
        _ = ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop)
        #expect(ledger.queueInstalled(ownedBy: .music, current: .inOrder) == shuffledLoop)
        #expect(ledger.activeSpace == .music)
        #expect(ledger.parkedMusicMode == nil)
        // Music after music changes nothing.
        #expect(ledger.queueInstalled(ownedBy: .music, current: shuffledLoop) == nil)
    }

    @Test("A switch touched during the book is the listener's latest word")
    func touchedSwitchKept() {
        var ledger = ListeningPlayModeLedger()
        _ = ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop)
        // "Play in order" entry point for music, or a toggle during the book.
        ledger.shuffleChanged()
        let restored = ledger.queueInstalled(
            ownedBy: .music,
            current: ListeningPlayMode(shuffleEnabled: false, repeatMode: .off)
        )
        #expect(restored == ListeningPlayMode(shuffleEnabled: false, repeatMode: .all))
    }

    @Test("Touching a switch during music is not remembered as a book change")
    func musicTouchesIgnored() {
        var ledger = ListeningPlayModeLedger()
        ledger.shuffleChanged()
        ledger.repeatChanged()
        #expect(!ledger.shuffleChangedDuringBook)
        #expect(!ledger.repeatChangedDuringBook)
    }

    @Test("A second book starts in order and keeps music parked")
    func bookAfterBook() {
        var ledger = ListeningPlayModeLedger()
        _ = ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop)
        ledger.repeatChanged()
        let looping = ListeningPlayMode(shuffleEnabled: false, repeatMode: .one)
        #expect(ledger.queueInstalled(ownedBy: .spokenWord, current: looping) == .inOrder)
        #expect(!ledger.repeatChangedDuringBook)
        #expect(ledger.queueInstalled(ownedBy: .music, current: .inOrder) == shuffledLoop)
    }

    @Test("Radio never moves the ledger")
    func radioIgnored() {
        var ledger = ListeningPlayModeLedger()
        #expect(ledger.queueInstalled(ownedBy: .radio, current: shuffledLoop) == nil)
        _ = ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop)
        #expect(ledger.queueInstalled(ownedBy: .radio, current: .inOrder) == nil)
        #expect(ledger.activeSpace == .spokenWord)
    }

    @Test("The ledger survives a relaunch")
    func codable() throws {
        var ledger = ListeningPlayModeLedger()
        _ = ledger.queueInstalled(ownedBy: .spokenWord, current: shuffledLoop)
        ledger.shuffleChanged()
        let data = try JSONEncoder().encode(ledger)
        #expect(try JSONDecoder().decode(ListeningPlayModeLedger.self, from: data) == ledger)
    }

    @Test("Only music crossfades, and only music tops up from the library")
    func transitions() {
        #expect(ListeningSpaceTransitionPolicy.allowsCrossfade(from: .music, to: .music))
        #expect(!ListeningSpaceTransitionPolicy.allowsCrossfade(from: .spokenWord, to: .spokenWord))
        #expect(!ListeningSpaceTransitionPolicy.allowsCrossfade(from: .spokenWord, to: .music))
        #expect(!ListeningSpaceTransitionPolicy.allowsCrossfade(from: .music, to: .spokenWord))
        #expect(ShuffleLibraryContinuationPolicy.continuesFromLibrary(currentSpace: .music))
        #expect(!ShuffleLibraryContinuationPolicy.continuesFromLibrary(currentSpace: .spokenWord))
        #expect(!ShuffleLibraryContinuationPolicy.continuesFromLibrary(currentSpace: nil))
    }

    @Test func podcastsSleepByEpisodeAndQueueLikeBooks() {
        let options = SleepTimerOptionPolicy.options(for: .podcast, hasChapters: true)
        #expect(options.contains(.endOfTrack))
        #expect(options.contains(.endOfChapter))
        #expect(!options.contains(.endOfBook))
        #expect(!SleepTimerOptionPolicy.options(for: .podcast, hasChapters: false).contains(.endOfChapter))
        #expect(ListeningSpace.podcast.playbackFamily == .spokenWord)
        #expect(ListeningSpace.radio.playbackFamily == .radio)

        var ledger = ListeningPlayModeLedger()
        let shuffled = ListeningPlayMode(shuffleEnabled: true, repeatMode: .all)
        #expect(ledger.queueInstalled(ownedBy: .podcast, current: shuffled) == .inOrder)
        #expect(ledger.activeSpace == .spokenWord)
        #expect(ledger.queueInstalled(ownedBy: .music, current: .inOrder) == shuffled)
    }
}
