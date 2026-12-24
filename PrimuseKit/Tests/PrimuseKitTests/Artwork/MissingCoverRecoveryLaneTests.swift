import Foundation
import Testing
@testable import PrimuseKit

@Suite("Reading missing covers back")
struct MissingCoverRecoveryLaneTests {
    private let picture = Data("picture".utf8)

    @Test("Songs sharing a cover wait for one read")
    func oneReadServesEveryoneWaiting() async {
        let lane = MissingCoverRecoveryLane(), log = ReadLog(), gate = Gate()
        let answers = await withTaskGroup(
            of: MissingCoverRecoveryLane.Answer.self, returning: [MissingCoverRecoveryLane.Answer].self
        ) { group in
            for track in 1...5 {
                group.addTask {
                    await lane.recover(reference: "cover", from: file("/Harbor/\(track).flac"), conditions: "wifi") {
                        await log.begin("/Harbor/\(track).flac")
                        await gate.wait()
                        await log.end()
                        return .recovered(picture)
                    }
                }
            }
            #expect(await eventually { await lane.waiterCount(for: "cover") == 5 })
            await gate.open()
            var answers: [MissingCoverRecoveryLane.Answer] = []
            for await answer in group { answers.append(answer) }
            return answers
        }
        #expect(answers == Array(repeating: .found(picture), count: 5))
        #expect(await log.started.count == 1)
    }

    @Test("A song whose neighbour had nothing reads its own file")
    func theNextSongReadsItsOwnFile() async {
        for neighbourOutcome in [
            MissingCoverRecoveryLane.Outcome.absent, .outOfReach, .failed, .interrupted, .replaced(Data("another".utf8)),
        ] {
            let lane = MissingCoverRecoveryLane(), log = ReadLog(), gate = Gate()
            async let first = lane.recover(reference: "cover", from: file("/Harbor/1.flac"), conditions: "wifi") {
                await log.begin("1")
                await gate.wait()
                return neighbourOutcome
            }
            #expect(await eventually { await log.started == ["1"] })
            async let second = lane.recover(reference: "cover", from: file("/Harbor/2.flac"), conditions: "wifi") {
                await log.begin("2")
                return .recovered(picture)
            }
            #expect(await eventually { await lane.waiterCount(for: "cover") == 2 })
            await gate.open()
            let answers = await (first, second)
            #expect(answers.1 == .found(picture))
            switch neighbourOutcome {
            case .absent: #expect(answers.0 == .absent)
            case .replaced(let data): #expect(answers.0 == .found(data))
            default: #expect(answers.0 == .unavailable)
            }
            #expect(await log.started == ["1", "2"])
        }
    }

    @Test("A failed read is not repeated for a while, unless the network or the source changes")
    func failuresWaitForAChangeOrForAWhile() async {
        let clock = TestClock()
        let lane = MissingCoverRecoveryLane(retryInterval: 300, now: { clock.now }), log = ReadLog()
        func ask(_ conditions: String) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(reference: "cover", from: file("/Harbor/1.flac"), conditions: conditions) {
                await log.begin(conditions)
                return .failed
            }
        }
        for _ in 0..<3 { #expect(await ask("wifi 1") == .unavailable) }
        #expect(await log.started == ["wifi 1"])
        #expect(await ask("wifi 2") == .unavailable)
        #expect(await log.started == ["wifi 1", "wifi 2"])

        // 源可能只是睡着了:网络没变,隔一阵也再试。
        clock.advance(299)
        _ = await ask("wifi 2")
        #expect(await log.started.count == 2)
        clock.advance(2)
        _ = await ask("wifi 2")
        #expect(await log.started.count == 3)

        // 还是不成的,越隔越久。
        clock.advance(301)
        _ = await ask("wifi 2")
        #expect(await log.started.count == 3)
        clock.advance(300)
        _ = await ask("wifi 2")
        #expect(await log.started.count == 4)
    }

    @Test("A dropped connection is asked again soon and does not hold up the source")
    func interruptionsAreShort() async {
        let clock = TestClock()
        let lane = MissingCoverRecoveryLane(
            retryInterval: 300, interruptedRetryInterval: 30, missesBeforePause: 1, now: { clock.now }
        ), log = ReadLog()
        func ask() async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(reference: "cover", from: file("/Harbor/1.flac"), conditions: "wifi") {
                await log.begin("read")
                return await log.started.count == 1 ? .interrupted : .recovered(picture)
            }
        }
        for _ in 0..<2 { #expect(await ask() == .unavailable) }
        #expect(await log.started.count == 1)
        #expect(await !lane.isPaused(sourceID: "drive", conditions: "wifi"))
        clock.advance(31)
        #expect(await ask() == .found(picture))
    }

    @Test("A cover out of reach of a ranged read is looked for again once the whole file is at hand")
    func outOfReachWaitsForTheWholeFile() async {
        let clock = TestClock()
        let lane = MissingCoverRecoveryLane(now: { clock.now }), log = ReadLog()
        func ask(_ conditions: String, hasWholeFile: Bool) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(
                reference: "cover", from: file("/Harbor/1.flac"), hasWholeFile: hasWholeFile, conditions: conditions
            ) {
                await log.begin(hasWholeFile ? "whole file" : "ranges")
                return hasWholeFile ? .recovered(picture) : .outOfReach
            }
        }
        // 说不准有没有,不能当成没有。
        #expect(await ask("wifi 1", hasWholeFile: false) == .unavailable)
        clock.advance(100_000)
        #expect(await ask("wifi 2", hasWholeFile: false) == .unavailable)
        #expect(await log.started == ["ranges"])
        #expect(await ask("wifi 2", hasWholeFile: true) == .found(picture))
        #expect(await log.started == ["ranges", "whole file"])
    }

    @Test("What a person asks for is tried again at once, except where the file is known to hold nothing")
    func explicitRequestsDoNotWait() async {
        let lane = MissingCoverRecoveryLane(missesBeforePause: 1), log = ReadLog()
        func ask(
            _ name: String, isExplicit: Bool, _ outcome: MissingCoverRecoveryLane.Outcome
        ) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(
                reference: name, from: file("/\(name)"), conditions: "wifi", isExplicit: isExplicit
            ) {
                await log.begin(name)
                return outcome
            }
        }
        #expect(await ask("asleep", isExplicit: false, .failed) == .unavailable)
        #expect(await lane.isPaused(sourceID: "drive", conditions: "wifi"))
        #expect(await ask("asleep", isExplicit: false, .recovered(picture)) == .unavailable)
        #expect(await log.started == ["asleep"])
        #expect(await ask("asleep", isExplicit: true, .recovered(picture)) == .found(picture))
        #expect(await log.started == ["asleep", "asleep"])
        // 找回来一张,说明这个源是好的。
        #expect(await !lane.isPaused(sourceID: "drive", conditions: "wifi"))

        for _ in 0..<2 { #expect(await ask("bare", isExplicit: true, .absent) == .absent) }
        #expect(await log.started == ["asleep", "asleep", "bare"])
    }

    @Test("A read that never comes back gives up its turn after a while")
    func hungReadsLetGo() async {
        let lane = MissingCoverRecoveryLane(maximumConcurrentReads: 1, maximumReadDuration: 0.5)
        let log = ReadLog(), gate = Gate()
        let hung = await lane.recover(reference: "hung", from: file("/hung"), conditions: "wifi") {
            await gate.wait()
            return .recovered(picture)
        }
        #expect(hung == .unavailable)
        // 轮得到下一首就行:机器忙的时候,它自己也可能赶不上这么短的期限。
        _ = await lane.recover(reference: "next", from: file("/next"), conditions: "wifi") {
            await log.begin("next")
            return .recovered(picture)
        }
        #expect(await eventually { await log.started == ["next"] })
        await gate.open()
    }

    @Test("A read nobody waits for gives up its turn even when it cannot be stopped")
    func abandonedReadsLetGo() async {
        let lane = MissingCoverRecoveryLane(maximumConcurrentReads: 1), log = ReadLog(), gate = Gate()
        let abandoned = Task {
            await lane.recover(reference: "stuck", from: file("/stuck"), conditions: "wifi") {
                await log.begin("stuck")
                await gate.wait()
                return .recovered(picture)
            }
        }
        #expect(await eventually { await log.started == ["stuck"] })
        abandoned.cancel()
        #expect(await abandoned.value == .unavailable)
        let next = await lane.recover(reference: "next", from: file("/next"), conditions: "wifi") { .recovered(picture) }
        #expect(next == .found(picture))
        await gate.open()
    }

    @Test("A file without the cover is not read again until the file changes")
    func absenceWaitsForAnotherFile() async {
        let lane = MissingCoverRecoveryLane(), log = ReadLog()
        func ask(_ conditions: String, revision: String) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(
                reference: "cover", from: file("/Harbor/1.flac", revision: revision), conditions: conditions
            ) {
                await log.begin(revision)
                return .absent
            }
        }
        #expect(await ask("wifi 1", revision: "old") == .absent)
        #expect(await ask("wifi 2", revision: "old") == .absent)
        #expect(await log.started == ["old"])
        #expect(await ask("wifi 2", revision: "new") == .absent)
        #expect(await log.started == ["old", "new"])
    }

    @Test("Not being allowed to read now does not count as an attempt")
    func postponedReadsAreAskedAgain() async {
        let lane = MissingCoverRecoveryLane(missesBeforePause: 1), log = ReadLog()
        for _ in 0..<3 {
            let answer = await lane.recover(reference: "cover", from: file("/Harbor/1.flac"), conditions: "wifi") {
                await log.begin("asked")
                return .postponed
            }
            #expect(answer == .unavailable)
        }
        #expect(await log.started.count == 3)
        #expect(await !lane.isPaused(sourceID: "drive", conditions: "wifi"))
    }

    @Test("Only a few files are read at a time, in the order they were asked for", arguments: [1, 2])
    func readsAFewAtATime(limit: Int) async {
        let lane = MissingCoverRecoveryLane(maximumConcurrentReads: limit), log = ReadLog(), gate = Gate()
        let names = (1...6).map(String.init)
        await withTaskGroup(of: Void.self) { group in
            for (index, name) in names.enumerated() {
                group.addTask {
                    _ = await lane.recover(reference: "cover \(name)", from: file("/\(name)"), conditions: "wifi") {
                        await log.begin(name)
                        await gate.wait()
                        await log.end()
                        return .recovered(picture)
                    }
                }
                // 一个个排上,先后才说得准。
                let reading = min(index + 1, limit), queued = index + 1 - reading
                #expect(await eventually { await log.started.count == reading })
                #expect(await eventually { await lane.queuedReadCount == queued })
            }
            await gate.open()
        }
        #expect(await log.mostAtOnce == limit)
        let started = await log.started
        #expect(Set(started) == Set(names))
        // 同时读两首时,两首谁先开口说不准。
        if limit == 1 { #expect(started == names) }
    }

    @Test("A source that keeps coming up empty is left alone for a while")
    func pausesASourceThatKeepsMissing() async {
        let clock = TestClock()
        let lane = MissingCoverRecoveryLane(missesBeforePause: 3, pause: 60, now: { clock.now }), log = ReadLog()
        func ask(_ name: String, source: String = "drive", conditions: String = "wifi") async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(reference: "cover \(name)", from: file("/\(name)", source: source), conditions: conditions) {
                await log.begin(name)
                return .absent
            }
        }
        for name in ["1", "2", "3"] { #expect(await ask(name) == .absent) }
        #expect(await lane.isPaused(sourceID: "drive", conditions: "wifi"))
        #expect(await ask("4") == .unavailable)
        #expect(await ask("other", source: "nas") == .absent)
        #expect(await log.started == ["1", "2", "3", "other"])

        // 换了网络就不用等了。
        #expect(await ask("4", conditions: "wired") == .absent)
        // 过了这一阵也一样;连着落空从头数。
        for name in ["5", "6"] { _ = await ask(name, conditions: "wired") }
        #expect(await ask("7", conditions: "wired") == .unavailable)
        clock.advance(61)
        #expect(await ask("7", conditions: "wired") == .absent)
    }

    @Test("A cover found in between starts the count over")
    func aFoundCoverResetsTheCount() async {
        let lane = MissingCoverRecoveryLane(missesBeforePause: 2)
        for name in ["1", "2", "3", "4", "5", "6"] {
            _ = await lane.recover(reference: "cover \(name)", from: file("/\(name)"), conditions: "wifi") {
                Int(name)! % 2 == 0 ? .recovered(picture) : .absent
            }
            #expect(await !lane.isPaused(sourceID: "drive", conditions: "wifi"))
        }
    }

    @Test("A read nobody waits for any more is stopped and not counted")
    func abandonedReadsStop() async {
        let lane = MissingCoverRecoveryLane(maximumConcurrentReads: 1), log = ReadLog()
        @Sendable func ask(_ name: String) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(reference: name, from: file("/\(name)"), conditions: "wifi") {
                await log.begin(name)
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                await log.end()
                return .failed
            }
        }
        let reading = Task { await ask("reading") }
        #expect(await eventually { await log.started == ["reading"] })
        let queued = Task { await ask("queued") }
        #expect(await eventually { await lane.queuedReadCount == 1 })

        // 还没轮到就走了的,不会再开始读。
        queued.cancel()
        #expect(await queued.value == .unavailable)
        #expect(await eventually { await lane.queuedReadCount == 0 })
        reading.cancel()
        #expect(await reading.value == .unavailable)
        #expect(await eventually { await log.running == 0 })
        #expect(await log.started == ["reading"])

        // 停下的不算试过,也没有占着名额。
        let again = await lane.recover(reference: "reading", from: file("/reading"), conditions: "wifi") { .recovered(picture) }
        #expect(again == .found(picture))
    }

    @Test("One row scrolling away does not stop the read another row waits for")
    func remainingWaitersKeepTheRead() async {
        let lane = MissingCoverRecoveryLane(), log = ReadLog(), gate = Gate()
        @Sendable func ask(_ path: String) async -> MissingCoverRecoveryLane.Answer {
            await lane.recover(reference: "cover", from: file(path), conditions: "wifi") {
                await log.begin(path)
                await gate.wait()
                return Task.isCancelled ? .failed : .recovered(picture)
            }
        }
        let leaving = Task { await ask("/1") }
        #expect(await eventually { await log.started == ["/1"] })
        let staying = Task { await ask("/2") }
        #expect(await eventually { await lane.waiterCount(for: "cover") == 2 })
        leaving.cancel()
        #expect(await leaving.value == .unavailable)
        await gate.open()
        #expect(await staying.value == .found(picture))
        #expect(await log.started == ["/1"])
    }
}

private func file(_ path: String, source: String = "drive", revision: String = "1") -> MissingCoverFile {
    MissingCoverFile(Song(
        id: path, title: "Paper boat", fileFormat: .flac, filePath: path, sourceID: source, fileSize: 1_000, revision: revision
    ))
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private actor ReadLog {
    private(set) var started: [String] = []
    private(set) var running = 0
    private(set) var mostAtOnce = 0

    func begin(_ name: String) {
        started.append(name)
        running += 1
        mostAtOnce = max(mostAtOnce, running)
    }

    func end() { running -= 1 }
}

private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSinceReferenceDate: 0)

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}
