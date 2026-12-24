import Foundation
import Testing
@testable import PrimuseKit

@Suite("Speed and key for one song")
struct SongSpeedPitchTests {
    typealias Policy = SongSpeedPitchSyncPolicy

    private let fast = MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2)
    private let tape = MusicSpeedPitch(mode: .varispeed, varispeedRate: 0.75)

    private func record(
        _ value: MusicSpeedPitch?,
        at seconds: TimeInterval,
        title: String = "Paper Lanterns",
        artist: String = "Quiet Band",
        duration: TimeInterval = 200
    ) -> SongSpeedPitchRecord {
        SongSpeedPitchRecord(
            value: value, updatedAt: Date(timeIntervalSince1970: seconds),
            title: title, artist: artist, songDuration: duration
        )
    }

    private func makeState(_ records: [String: SongSpeedPitchRecord]) -> SongSpeedPitchSyncState {
        SongSpeedPitchSyncState(records: records)
    }

    // MARK: The numbers

    @Test("Speed and key stay inside what the player can do, whoever wrote them")
    func clamping() {
        let wild = MusicSpeedPitch(mode: .independent, independentRate: 9, pitchSemitones: 40, varispeedRate: .nan)
        #expect(wild.independentRate == VarispeedPolicy.rateRange.upperBound)
        #expect(wild.pitchSemitones == PlaybackPitchPolicy.range.upperBound)
        #expect(wild.varispeedRate == VarispeedPolicy.defaultRate)

        var value = MusicSpeedPitch()
        value.setRate(0.1)
        value.setPitchSemitones(-40)
        #expect(value.rate == VarispeedPolicy.rateRange.lowerBound)
        #expect(value.pitchSemitones == PlaybackPitchPolicy.range.lowerBound)
        value.setVarispeedRate(5)
        #expect(value.rate == VarispeedPolicy.rateRange.upperBound)
    }

    @Test("Each way of controlling speed keeps its own numbers, and a reset clears only the one in use")
    func modesKeepTheirNumbers() {
        var value = fast
        value.setVarispeedRate(0.75)
        #expect(value.mode == .varispeed)
        #expect(value.rate == 0.75)
        value.setRate(0.9)
        #expect(value.varispeedRate == 0.9)
        #expect(value.independentRate == 1.25, "Changing the linked speed leaves the separate one alone.")

        value.setMode(.independent)
        #expect(value.rate == 1.25)
        #expect(value.pitchSemitones == 2)
        value.resetActiveMode()
        #expect(value == MusicSpeedPitch(varispeedRate: 0.9))
        value.setMode(.varispeed)
        value.resetActiveMode()
        #expect(value == MusicSpeedPitch(mode: .varispeed))
    }

    @Test("Two songs carry over only when speed and key are heard the same")
    func soundsLike() {
        let plain = AppliedMusicSpeedPitch(rate: 1, pitchSemitones: 0, linksPitchToSpeed: false)
        let quick = AppliedMusicSpeedPitch(rate: 1.25, pitchSemitones: 0, linksPitchToSpeed: false)
        let quickTape = AppliedMusicSpeedPitch(rate: 1.25, pitchSemitones: 0, linksPitchToSpeed: true)
        let higher = AppliedMusicSpeedPitch(rate: 1, pitchSemitones: 2, linksPitchToSpeed: false)
        #expect(plain.soundsLike(plain))
        #expect(quick.soundsLike(quick))
        #expect(!plain.soundsLike(quick))
        #expect(!plain.soundsLike(higher))
        #expect(!quick.soundsLike(quickTape), "The same speed, but one of them changes key with it.")
        // With key linked to speed the separate key is not applied, and at normal speed nothing else is heard.
        let restingTape = AppliedMusicSpeedPitch(rate: 1, pitchSemitones: 3, linksPitchToSpeed: true)
        #expect(plain.soundsLike(restingTape))
        #expect(restingTape.soundsLike(plain))
    }

    // MARK: The switch

    @Test("Turning it on gives this song the numbers shown and other songs the ones they had")
    func turningOn() {
        let normal = MusicSpeedPitch()
        var songSwitch = SongSpeedPitchSwitch()
        songSwitch.songBegan()
        // The listener moved the speed and the key in the player first and found the switch afterwards.
        let halfway = MusicSpeedPitch(independentRate: 1.25)
        songSwitch.generalAdjusted(from: normal, to: halfway)
        songSwitch.generalAdjusted(from: halfway, to: fast)
        let values = songSwitch.turnOn(general: fast)
        #expect(values.own == fast)
        #expect(values.general == normal)
    }

    @Test("A speed set for everything, in Settings or on another device, is not taken back")
    func turningOnLeavesTheGeneralSettingAlone() {
        var songSwitch = SongSpeedPitchSwitch()
        songSwitch.songBegan()
        let untouched = songSwitch.turnOn(general: fast)
        #expect(untouched.own == fast)
        #expect(untouched.general == fast)

        // Moved in the player, then set in Settings: what Settings says stays.
        songSwitch.songBegan()
        songSwitch.generalAdjusted(from: MusicSpeedPitch(), to: fast)
        let fromSettings = songSwitch.turnOn(general: tape)
        #expect(fromSettings.own == tape)
        #expect(fromSettings.general == tape)

        // Set in Settings first and moved in the player afterwards: back to what Settings said.
        songSwitch.songBegan()
        songSwitch.generalAdjusted(from: MusicSpeedPitch(), to: fast)
        songSwitch.generalAdjusted(from: tape, to: MusicSpeedPitch(independentRate: 0.75))
        let moved = songSwitch.turnOn(general: MusicSpeedPitch(independentRate: 0.75))
        #expect(moved.general == tape)
    }

    @Test("Off and on again brings the song's numbers back, unless something was changed in between")
    func offAndOnAgain() {
        let normal = MusicSpeedPitch()
        var songSwitch = SongSpeedPitchSwitch()
        songSwitch.songBegan()
        songSwitch.turnOff(own: tape, general: normal)
        let again = songSwitch.turnOn(general: normal)
        #expect(again.own == tape)
        #expect(again.general == normal)

        songSwitch.turnOff(own: tape, general: normal)
        songSwitch.generalAdjusted(from: normal, to: fast)
        let changed = songSwitch.turnOn(general: fast)
        #expect(changed.own == fast, "What the panel shows now is what the song gets.")
        #expect(changed.general == normal)

        songSwitch.turnOff(own: tape, general: normal)
        songSwitch.songBegan()
        let nextSong = songSwitch.turnOn(general: normal)
        #expect(nextSong.own == normal, "Another song starts over.")
    }

    // MARK: Writing and reading

    @Test("Records survive being written and read, down to the moment they were made")
    func roundTrip() throws {
        let state = makeState([
            "a": record(fast, at: 1_700_000_000.123),
            "b": record(tape, at: 1_700_000_100.456),
            "plain": record(MusicSpeedPitch(), at: 1_700_000_200),
            "off": record(nil, at: 1_700_000_300),
        ])
        let data = try #require(Policy.encode(state))
        let read = try #require(Policy.decode(data))
        #expect(read == state)
        #expect(read.records["plain"]?.value == MusicSpeedPitch(), "Normal speed kept for one song is still a choice.")
        #expect(Policy.encode(read) == data)
        #expect(Policy.decode(nil) == nil)
        #expect(Policy.decode(Data()) == nil)
    }

    @Test("What another version wrote still reads, and one unreadable record does not take the others along")
    func tolerantReading() throws {
        let json = """
        {"r":{
          "x":{"s":{"m":"somethingNew","r":1.25,"p":99,"v":7},"u":1700000000,"t":"Paper Lanterns","a":"Quiet Band","d":200},
          "broken":{"u":"not a date"}
        }}
        """
        let read = try #require(Policy.decode(Data(json.utf8)))
        #expect(Array(read.records.keys) == ["x"])
        #expect(read.records["x"]?.value == MusicSpeedPitch(
            independentRate: 1.25,
            pitchSemitones: PlaybackPitchPolicy.range.upperBound,
            varispeedRate: VarispeedPolicy.rateRange.upperBound
        ))
    }

    // MARK: Between devices

    @Test("The later change wins on every device, and a tie is settled the same way everywhere")
    func laterChangeWins() {
        let here = makeState(["a": record(fast, at: 100), "b": record(tape, at: 300)])
        let there = makeState(["a": record(tape, at: 200), "b": record(nil, at: 250), "c": record(fast, at: 10)])
        let merged = Policy.merge(here, there)
        #expect(merged == Policy.merge(there, here))
        #expect(merged.records == ["a": record(tape, at: 200), "b": record(tape, at: 300), "c": record(fast, at: 10)])

        let on = makeState(["a": record(fast, at: 100)])
        let off = makeState(["a": record(nil, at: 100)])
        let other = makeState(["a": record(tape, at: 100)])
        #expect(Policy.merge(on, off) == on)
        #expect(Policy.merge(off, on) == on)
        #expect(Policy.merge(on, other) == Policy.merge(other, on))

        // Both devices filled in the length of the same record on their own: they must settle on one,
        // or each would keep sending its copy back.
        let measured = makeState(["a": record(fast, at: 100, duration: 200)])
        let measuredElsewhere = makeState(["a": record(fast, at: 100, duration: 200.4)])
        #expect(Policy.merge(measured, measuredElsewhere) == Policy.merge(measuredElsewhere, measured))
    }

    @Test("The same song under another id is found by title, artist and about the same length")
    func sameSongUnderAnotherID() {
        let records = ["phone": record(fast, at: 100), "live": record(tape, at: 500, duration: 320)]
        func resolved(_ id: String, duration: TimeInterval) -> MusicSpeedPitch? {
            Policy.resolvedRecord(
                songID: id, songDuration: duration, records: records, twinIDs: ["phone", "live"]
            )?.value
        }
        #expect(resolved("mac", duration: 201) == fast)
        #expect(resolved("mac", duration: 320) == tape)
        #expect(resolved("mac", duration: 260) == nil, "Another recording that happens to share the name")
        #expect(resolved("mac", duration: 0) == nil, "A name alone does not say which recording this is.")
        #expect(resolved("phone", duration: 200) == fast)
        #expect(resolved("phone", duration: 0) == fast, "Its own record needs no name to be found.")
        #expect(
            Policy.matchKey(title: "Paper  LANTERNS", artist: "quiet band")
                == Policy.matchKey(title: "paper lanterns", artist: "Quiet Band")
        )
    }

    /// A scan names a file it has not read yet after the file, with no artist and no length.
    @Test("Files that merely share a name stay apart until their lengths agree")
    func unreadFilesWithTheSameName() {
        let pinned = record(fast, at: 100, title: "01", artist: "", duration: 240)
        let pinnedUnread = record(tape, at: 200, title: "01", artist: "", duration: 0)
        let records = ["first": pinned, "unread": pinnedUnread]
        func resolved(_ id: String, duration: TimeInterval) -> MusicSpeedPitch? {
            Policy.resolvedRecord(
                songID: id, songDuration: duration, records: records, twinIDs: ["first", "unread"]
            )?.value
        }
        #expect(resolved("other", duration: 0) == nil)
        #expect(resolved("other", duration: 187) == nil)
        #expect(resolved("other", duration: 240) == fast)
        #expect(resolved("unread", duration: 0) == tape)

        let ids = Policy.sameSongIDs(songID: "unread", songDuration: 0, records: records, twinIDs: ["first", "unread"])
        #expect(ids == ["unread"], "Turning this one off must not reach the other song.")
        #expect(Policy.listed(makeState(records)).map(\.id) == ["unread", "first"], "Both are listed, so both can be removed.")
    }

    @Test("What a record lacked when it was made is filled in later, and is never replaced by less")
    func completingARecord() throws {
        let unread = record(fast, at: 100, title: "01 paper-lanterns", artist: "", duration: 0)
        let measured = try #require(Policy.completed(unread, title: "01 paper-lanterns", artist: "", songDuration: 200))
        #expect(measured.songDuration == 200)
        #expect(measured.title == "01 paper-lanterns")
        let read = try #require(Policy.completed(measured, title: "Paper Lanterns", artist: "Quiet Band", songDuration: 200.3))
        #expect(read.title == "Paper Lanterns")
        #expect(read.artist == "Quiet Band")
        #expect(read.songDuration == 200)
        #expect(read.value == fast)

        // It reaches the other devices, but does not outrank a change made there.
        #expect(Policy.wins(measured, over: unread))
        #expect(Policy.wins(read, over: measured))
        #expect(Policy.wins(record(nil, at: 100.5), over: read))
        let data = try #require(Policy.encode(makeState(["a": read])))
        #expect(Policy.decode(data)?.records["a"] == read, "Written and read back, it is still the same moment.")

        #expect(Policy.completed(read, title: "01 paper-lanterns", artist: "", songDuration: 0) == nil)
        #expect(Policy.completed(read, title: "Harbour Light", artist: "Quiet Band", songDuration: 187) == nil)
    }

    @Test("Turning a song off turns off every copy of it, so an older one cannot come back later")
    func turningOffEveryCopy() throws {
        let start = makeState([
            "phone": record(fast, at: 100),
            "mac": record(tape, at: 200),
            "other": record(fast, at: 50, title: "Harbour Light"),
        ])
        let ids = Policy.sameSongIDs(
            songID: "phone", songDuration: 200, records: start.records, twinIDs: ["phone", "mac"]
        )
        #expect(ids == ["phone", "mac"])
        let off = Policy.turnedOff(ids, in: start, now: Date(timeIntervalSince1970: 1_000))
        #expect(off.records["phone"] == record(nil, at: 1_000))
        #expect(off.records["mac"] == record(nil, at: 1_000))
        #expect(off.records["other"] == start.records["other"])
        #expect(Policy.turnedOff(ids, in: off, now: Date(timeIntervalSince1970: 2_000)) == off, "Already off")

        // One tombstone goes first when there are too many records; what is left still says off.
        let capped = Policy.capped(off, capacity: 2)
        #expect(capped.records["other"]?.value == fast)
        let left = try #require(Policy.resolvedRecord(
            songID: "phone", songDuration: 200, records: capped.records, twinIDs: ["phone", "mac"]
        ))
        #expect(left.value == nil)
    }

    @Test("A change made here beats the one it replaces even when the other device's clock runs ahead")
    func clocksThatRunAhead() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(Policy.changeDate(now: now, replacing: nil) == now)
        #expect(Policy.changeDate(now: now, replacing: record(fast, at: 900)) == now)

        let ahead = record(fast, at: 5_000)
        let mine = SongSpeedPitchRecord(
            value: tape, updatedAt: Policy.changeDate(now: now, replacing: ahead),
            title: ahead.title, artist: ahead.artist, songDuration: ahead.songDuration
        )
        #expect(Policy.wins(mine, over: ahead))

        let there = makeState(["a": ahead])
        let off = Policy.turnedOff(["a"], in: there, now: now)
        let merged = try #require(Policy.merge(there, off).records["a"])
        #expect(merged.value == nil)
    }

    // MARK: Limits

    @Test("Songs turned off are remembered for a while, then forgotten; songs still on are kept")
    func forgettingWhatWasTurnedOff() {
        let state = makeState([
            "on": record(fast, at: 0),
            "longOff": record(nil, at: 1_000),
            "justOff": record(nil, at: 1_001),
        ])
        let retained = Policy.retained(state, now: Date(timeIntervalSince1970: 1_000 + Policy.tombstoneLifetime))
        #expect(Set(retained.records.keys) == ["on", "justOff"])
    }

    @Test("Past the limit the ones turned off go first, then the ones set longest ago")
    func droppingTheOldest() {
        let state = makeState([
            "first": record(fast, at: 10),
            "second": record(tape, at: 20),
            "third": record(fast, at: 30),
            "off": record(nil, at: 40),
        ])
        #expect(Policy.capped(state, capacity: 4) == state)
        #expect(Set(Policy.capped(state, capacity: 3).records.keys) == ["first", "second", "third"])
        #expect(Set(Policy.capped(state, capacity: 2).records.keys) == ["second", "third"])
    }

    @Test("A full list of ordinary songs fits what goes to iCloud; a larger one sends the newest")
    func uploadSize() throws {
        var records: [String: SongSpeedPitchRecord] = [:]
        for index in 0..<Policy.capacity {
            let id = String(format: "%064lx", index)
            records[id] = record(fast, at: 1_700_000_000.123 + TimeInterval(index), title: "A Song Called \(index)", duration: 213.47)
        }
        let all = makeState(records)
        #expect(Policy.uploadState(all) == all)

        let budget = 4_096
        let upload = Policy.uploadState(all, byteBudget: budget)
        let data = try #require(Policy.encode(upload))
        #expect(data.count <= budget)
        #expect(upload.records[String(format: "%064lx", Policy.capacity - 1)] != nil)
        #expect(upload.records[String(format: "%064lx", 0)] == nil)
    }

    @Test("The list shows each song once, newest first, without the ones turned off")
    func listing() {
        let state = makeState([
            "phone": record(fast, at: 100),
            "mac": record(tape, at: 200),
            "harbour": record(fast, at: 300, title: "Harbour Light"),
            "tide": record(fast, at: 50, title: "Low Tide"),
            "tideElsewhere": record(nil, at: 400, title: "Low Tide"),
            "live": record(tape, at: 10, duration: 320),
        ])
        #expect(Policy.listed(state).map(\.id) == ["harbour", "mac", "live"])
        #expect(Policy.listed(.empty).isEmpty)
    }
}
