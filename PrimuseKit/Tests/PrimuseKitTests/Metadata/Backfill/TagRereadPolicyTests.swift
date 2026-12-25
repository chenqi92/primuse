import Foundation
import Testing
@testable import PrimuseKit

@Suite("Rules for reading file tags again")
struct TagRereadPolicyTests {
    @Test("Sources read file by file can be read again; server libraries keep the server's tags")
    func answersPerSourceType() {
        let readable: [MusicSourceType] = [
            .local, .smb, .webdav, .openList, .ftp, .sftp, .nfs, .s3, .synology, .qnap, .baiduPan, .googleDrive, .pcloud,
        ]
        for type in readable {
            #expect(TagRereadPolicy.answer(for: type, isEnabled: true, isOffline: false) == .readable, "\(type)")
        }
        let suppliedByServer: [MusicSourceType] = [
            .navidrome, .subsonic, .jellyfin, .emby, .plex, .fnMusic, .songloft, .audiobookshelf, .tingReader,
            .synologyAudioStation, .upnp, .appleMusic,
        ]
        for type in suppliedByServer {
            for isEnabled in [true, false] {
                #expect(TagRereadPolicy.answer(for: type, isEnabled: isEnabled, isOffline: true) == .tagsComeFromTheServer, "\(type)")
            }
        }
    }

    @Test("A source that is off or kept offline says so")
    func offAndOffline() {
        #expect(TagRereadPolicy.answer(for: .smb, isEnabled: false, isOffline: true) == .turnedOff)
        #expect(TagRereadPolicy.answer(for: .smb, isEnabled: true, isOffline: true) == .offline)
    }

    @Test("CUE tracks and stream links have no tags of their own")
    func songsWithoutTheirOwnTags() {
        #expect(TagRereadPolicy.hasOwnTags(filePath: "/Music/Harbour.flac", isCUETrack: false))
        #expect(!TagRereadPolicy.hasOwnTags(filePath: "/Music/Harbour.flac", isCUETrack: true))
        #expect(!TagRereadPolicy.hasOwnTags(filePath: "/Music/Harbour Radio.STRM", isCUETrack: false))
    }

    @Test("A few songs start at once, more ask first")
    func largeBatches() {
        #expect(!TagRereadPolicy.isLarge(1))
        #expect(!TagRereadPolicy.isLarge(TagRereadPolicy.immediateLimit))
        #expect(TagRereadPolicy.isLarge(TagRereadPolicy.immediateLimit + 1))
    }

    @Test("An unreachable source is waited for, longer each time, until something is read again")
    func outageBacksOff() {
        var outage = TagRereadOutage()
        for song in ["a", "b"] { _ = outage.noteUnreachable(song) }
        #expect(!outage.shouldWait)
        let givesUp = outage.noteUnreachable("c")
        #expect(!givesUp)
        #expect(outage.shouldWait)
        var waits: [TimeInterval] = []
        for round in 0..<8 {
            waits.append(outage.beginWait())
            #expect(!outage.shouldWait)
            _ = outage.noteUnreachable("next-\(round)")
            #expect(outage.shouldWait)
        }
        #expect(waits == [15, 30, 60, 120, 300, 600, 600, 600])
        outage.noteReached("a")
        #expect(!outage.shouldWait)
        let afterRecovery = outage.beginWait()
        #expect(afterRecovery == 15)
        // 偶尔一首连不上、下一首又好了的,不停下来。
        var flaky = TagRereadOutage()
        for index in 0..<10 {
            _ = flaky.noteUnreachable("bad-\(index)")
            flaky.noteReached("good-\(index)")
        }
        #expect(!flaky.shouldWait)
    }

    @Test("A source that keeps timing out is given a rest too")
    func stumblesAddUp() {
        var outage = TagRereadOutage()
        outage.noteStumble()
        outage.noteStumble()
        #expect(!outage.shouldWait)
        outage.noteStumble()
        #expect(outage.shouldWait)
        let wait = outage.beginWait()
        #expect(wait == 15)
        outage.noteReached("a")
        outage.noteStumble()
        #expect(!outage.shouldWait)
    }

    @Test("A file that breaks the connection every time counts as failed and lets the others go on")
    func oneBadFileDoesNotHoldTheBatch() {
        var outage = TagRereadOutage()
        var results: [Bool] = []
        for _ in 0..<4 {
            results.append(outage.noteUnreachable("broken"))
            if outage.shouldWait { _ = outage.beginWait() }
        }
        #expect(results == [false, false, false, true])
        // 又被点名重读时从头数起。
        let again = outage.noteUnreachable("broken")
        #expect(!again)
    }
}

/// 两条真的读取队列,照回填服务里那样接在一起:自动补读一直有活,用户点了一大批重读。
@Suite("Reading slots shared by a long reread and automatic reading", .timeLimit(.minutes(1)))
@MainActor
struct TagRereadSlotShareTests {
    @MainActor
    private final class Bench {
        let slots: Int
        let delay: TimeInterval
        var share = TagRereadSlotShare()
        private(set) var automaticDone = 0
        private(set) var rereadDone = 0
        private(set) var mostAtOnce = 0
        private(set) var mostAutomaticAtOnce = 0
        private(set) var mostRereadsAtOnce = 0
        private let automatic = MetadataReadScheduler<Int, Int>()
        private let reread = MetadataReadScheduler<Int, Int>()
        private var isReadingAutomatically = false
        private var isRereading = false
        private var automaticNow = 0
        private var rereadsNow = 0

        init(slots: Int, delay: TimeInterval = 0) {
            self.slots = slots
            self.delay = delay
            automatic.slotReleased = { [weak self] in self?.reread.configurationChanged() }
            reread.slotReleased = { [weak self] in self?.automatic.configurationChanged() }
        }

        private func limits(_ workerCount: Int) -> MetadataBackfillExecutionLimits {
            .init(workerCount: workerCount, snapshotLimit: 96, interRequestDelay: delay, flushInterval: 30)
        }

        func readAutomatically(_ count: Int) async {
            isReadingAutomatically = true
            await automatic.run(
                items: Array(0..<count),
                limits: { [self] in
                    limits(isRereading
                        ? share.automaticWorkers(slots: slots, rereadsInFlight: reread.inFlightCount) : slots)
                },
                read: { [self] song in
                    automaticNow += 1
                    mostAutomaticAtOnce = max(mostAutomaticAtOnce, isRereading ? automaticNow : 0)
                    await readFile()
                    automaticNow -= 1
                    return song
                },
                completed: { [self] _, _ in
                    automaticDone += 1
                    share.automaticReadOne()
                    reread.configurationChanged()
                }
            )
            isReadingAutomatically = false
            reread.configurationChanged()
        }

        func rereadTags(_ count: Int) async {
            isRereading = true
            automatic.configurationChanged()
            await reread.run(
                items: Array(0..<count),
                limits: { [self] in
                    limits(isReadingAutomatically
                        ? share.rereadWorkers(slots: slots, automaticInFlight: automatic.inFlightCount) : slots)
                },
                read: { [self] song in
                    rereadsNow += 1
                    mostRereadsAtOnce = max(mostRereadsAtOnce, rereadsNow)
                    await readFile()
                    rereadsNow -= 1
                    return song
                },
                completed: { [self] _, _ in
                    rereadDone += 1
                    share.rereadReadOne()
                    automatic.configurationChanged()
                }
            )
            isRereading = false
            automatic.configurationChanged()
        }

        private func readFile() async {
            mostAtOnce = max(mostAtOnce, automaticNow + rereadsNow)
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test("One slot is used in turns: a reread finishes beside a full automatic queue, which goes on too")
    func oneSlotIsUsedInTurns() async {
        let bench = Bench(slots: 1)
        let automatic = Task { await bench.readAutomatically(100_000) }
        while bench.automaticDone < 3 { await Task.yield() }
        let before = bench.automaticDone
        await bench.rereadTags(60)
        let meanwhile = bench.automaticDone - before
        automatic.cancel()
        await automatic.value
        #expect(bench.rereadDone == 60)
        #expect((55...65).contains(meanwhile), "\(meanwhile) songs were read automatically meanwhile")
        #expect(bench.mostAtOnce == 1)
    }

    @Test("With more slots one stays with automatic reading and the reread keeps the others")
    func oneOfSeveralSlotsStaysAutomatic() async {
        let bench = Bench(slots: 3)
        let automatic = Task { await bench.readAutomatically(100_000) }
        while bench.automaticDone < 6 { await Task.yield() }
        await bench.rereadTags(200)
        automatic.cancel()
        await automatic.value
        #expect(bench.rereadDone == 200)
        #expect(bench.mostAutomaticAtOnce == 1)
        #expect(bench.mostRereadsAtOnce == 2)
        #expect(bench.mostAtOnce == 3)
    }

    @Test("A reread alone uses every slot, and takes them back when automatic reading is done")
    func everySlotWhenNothingElseReads() async {
        let bench = Bench(slots: 2)
        let automatic = Task { await bench.readAutomatically(20) }
        while bench.automaticDone < 2 { await Task.yield() }
        await bench.rereadTags(300)
        await automatic.value
        #expect(bench.automaticDone == 20)
        #expect(bench.rereadDone == 300)
        #expect(bench.mostRereadsAtOnce == 2)
        #expect(bench.mostAtOnce == 2)
    }

    /// 只有一个位、每首之间要歇一会儿(放着歌、低电量):自动补读排上的那一首还没开读就轮到了重读,它放回去时要叫醒另一边,
    /// 不然两边都等着对方。
    @Test("A read put back before it started hands its slot over")
    func aReadPutBackHandsItsSlotOver() async {
        let bench = Bench(slots: 1, delay: 0.02)
        let automatic = Task { await bench.readAutomatically(100_000) }
        for _ in 0..<5 {
            let before = bench.automaticDone
            while bench.automaticDone == before { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(5))
            await bench.rereadTags(2)
        }
        automatic.cancel()
        await automatic.value
        #expect(bench.rereadDone == 10)
        #expect(bench.mostAtOnce == 1)
    }

    @Test("No slot at all stays none")
    func nothingIsReadWithoutSlots() {
        var share = TagRereadSlotShare()
        for _ in 0..<2 {
            #expect(share.automaticWorkers(slots: 0, rereadsInFlight: 0) == 0)
            #expect(share.rereadWorkers(slots: 0, automaticInFlight: 0) == 0)
            share.rereadReadOne()
        }
        // 三个位都给出去了才开读自动补读的那一批:先空出一个,它才排得上。
        #expect(share.automaticWorkers(slots: 3, rereadsInFlight: 3) == 0)
        #expect(share.rereadWorkers(slots: 3, automaticInFlight: 0) == 2)
        #expect(share.automaticWorkers(slots: 3, rereadsInFlight: 2) == 1)
        // 别的音乐源上也有一大批在重读:合起来不超。
        #expect(share.rereadWorkers(slots: 3, automaticInFlight: 1, othersInFlight: 2) == 0)
    }
}
