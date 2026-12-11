import Foundation
import Testing
@testable import PrimuseKit

@Suite("Song script cursor")
struct SongScriptCursorTests {
    @Test("Sequential playback crosses every beat and segment exactly once with amortized constant steps")
    func sequentialAdvance() {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        var cursor = SongScriptCursor(timeline: timeline)
        var beatsCrossed = 0
        var segmentsCrossed = 0
        var downbeats = 0
        var lastBeat = -2
        let frames = Int(timeline.beatTimes.last! * 60) + 30
        for frame in 0...frames {
            let position = cursor.advance(to: Double(frame) / 60)
            if position.crossedBeat { beatsCrossed += 1 }
            if position.crossedSegment { segmentsCrossed += 1 }
            if position.crossedDownbeat { downbeats += 1 }
            #expect(position.beatIndex >= lastBeat)
            #expect(position.beatPhase >= 0 && position.beatPhase < 1)
            lastBeat = position.beatIndex
        }
        #expect(beatsCrossed == timeline.beatTimes.count - 1)
        #expect(segmentsCrossed == timeline.segments.count - 1)
        #expect(downbeats == (timeline.beatTimes.count - 1) / 4)
        #expect(cursor.steps <= timeline.beatTimes.count + timeline.segments.count + timeline.climaxes.count)
    }

    @Test("Seeking forward and backward lands on the binary-search answer and does not report crossings")
    func seeking() {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        var cursor = SongScriptCursor(timeline: timeline)
        _ = cursor.advance(to: 1)
        for target in [70.25, 12.0, 95.9, 0.1, 47.99] {
            let position = cursor.advance(to: target)
            let beat = timeline.beat(at: target)
            #expect(position.beatIndex == beat)
            #expect(position.segmentIndex == timeline.segment(ofBeat: max(beat, 0)))
            #expect(!position.crossedBeat)
            #expect(!position.crossedSegment)
        }
    }

    @Test("Position knows the bar, the next segment and the next climax")
    func positionDetails() {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        var cursor = SongScriptCursor(timeline: timeline)
        // 第 50 拍（25 秒）：在第二段主歌里，副歌（第 64 拍）前 14 拍，第一次高潮的蓄力从第 56 拍开始。
        let position = cursor.advance(to: 25.1)
        #expect(position.beatIndex == 50)
        #expect(position.beatInBar == 2)
        #expect(position.barIndex == 12)
        #expect(position.alignedBeat == 13 * 4 + 2)
        #expect(position.segmentIndex == 1)
        #expect(position.beatsToNextSegment == 14)
        #expect(position.beatsToNextClimax == 14)
        #expect(position.buildProgress == nil)
        let building = cursor.advance(to: 30.25)
        #expect(building.buildProgress != nil)
        #expect((building.buildProgress ?? 0) > 0.5)
        #expect(abs(building.loudness - 0.45) < 0.01)
    }

    @Test("Before the first beat the phase is extrapolated from the first period")
    func beforeTheFirstBeat() {
        let script = SongScriptFixtures.script(start: 2, sections: [.init(beats: 32, group: 0, kind: .verse)])
        var cursor = SongScriptCursor(timeline: SongScriptFixtures.timeline(script))
        let position = cursor.advance(to: 1.875)
        #expect(position.beatIndex == -1)
        #expect(abs(position.beatPhase - 0.75) < 1e-6)
        #expect(position.segmentIndex == 0)
    }
}

@Suite("Song script encoding and cache")
struct SongScriptStoreTests {
    static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("song-script-tests-\(UUID().uuidString)")
    }

    @Test("Encoded script round-trips and stays small")
    func roundTrip() throws {
        let script = SongScriptFixtures.popSong(cues: [[.drums: 0.8], [.singing: 0.6]])
        let data = try script.encoded()
        #expect(data.count < 16 * 1024)
        let decoded = try #require(SongScript.decoded(from: data))
        #expect(decoded == script)
        #expect(decoded.beatTimes.count == 192)
        #expect(abs(decoded.beatTimes[10] - 5) < 0.001)
        #expect(decoded.cue(.drums, segment: 0).map { abs($0 - 0.8) < 0.01 } == true)
        #expect(decoded.has(.singing, segment: 1) == true)
        #expect(decoded.has(.guitar, segment: 1) == false)
    }

    @Test("Least recently used scripts are evicted past the capacity")
    func evictsLeastRecentlyUsed() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SongScriptStore(directory: directory, capacity: 3)
        let script = SongScriptFixtures.popSong()
        for key in ["a", "b", "c"] {
            await store.store(script, forKey: key, fileVersion: nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await store.script(forKey: "a", fileVersion: nil) != nil)
        try await Task.sleep(for: .milliseconds(20))
        await store.store(script, forKey: "d", fileVersion: nil)
        #expect(await store.count() == 3)
        #expect(await store.script(forKey: "b", fileVersion: nil) == nil)
        #expect(await store.script(forKey: "a", fileVersion: nil) != nil)
        #expect(await store.script(forKey: "d", fileVersion: nil) != nil)
    }

    @Test("Other versions are dropped, changed files and corrupt entries read as missing")
    func invalidation() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stale = directory.appendingPathComponent("v0-c0", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        let store = SongScriptStore(directory: directory, capacity: 10)
        await store.store(SongScriptFixtures.popSong(), forKey: "song", fileVersion: "100:1")
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(await store.script(forKey: "song", fileVersion: "100:1") != nil)
        #expect(await store.script(forKey: "song", fileVersion: "200:2") == nil)
        let file = directory.appendingPathComponent(SongScriptStore.versionDirectoryName)
            .appendingPathComponent("song.plist")
        try Data("broken".utf8).write(to: file)
        #expect(await store.script(forKey: "song", fileVersion: nil) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Cache key follows the analysed window: CUE tracks and playback ranges get their own script")
    func keyFollowsWindow() {
        var track = Song(id: "t1", title: "One", duration: 200, fileFormat: .flac, filePath: "/music/album.flac", sourceID: "src")
        track.cueStartTime = 0
        track.cueEndTime = 200
        var second = track
        second.id = "t2"
        second.cueStartTime = 200
        second.cueEndTime = 400
        #expect(SongScriptStore.key(for: track) != SongScriptStore.key(for: second))
        let ranged = track.playing(AppliedSongPlaybackRange(start: 30, end: 120, songDuration: 200))
        #expect(SongScriptStore.key(for: ranged) != SongScriptStore.key(for: track))
        let window = SongScriptAnalysisPolicy.window(for: ranged)
        #expect(window.fileStart == 30)
        #expect(window.fileEnd == 120)
        #expect(window.songStart == 30)
        let cueWindow = SongScriptAnalysisPolicy.window(for: second)
        #expect(cueWindow.fileStart == 200)
        #expect(cueWindow.songStart == 0)
    }

    @Test("Only music between 20 seconds and 20 minutes is analysed")
    func eligibility() {
        let song = Song(id: "s", title: "Song", duration: 240, fileFormat: .flac, filePath: "/music/song.flac", sourceID: "src")
        #expect(SongScriptAnalysisPolicy.isEligible(song, contentKind: .music))
        let long = Song(id: "l", title: "Mix", duration: 21 * 60, fileFormat: .flac, filePath: "/music/mix.flac", sourceID: "src")
        #expect(!SongScriptAnalysisPolicy.isEligible(long, contentKind: .music))
        let short = Song(id: "x", title: "Jingle", duration: 10, fileFormat: .flac, filePath: "/music/jingle.flac", sourceID: "src")
        #expect(!SongScriptAnalysisPolicy.isEligible(short, contentKind: .music))
        #expect(!SongScriptAnalysisPolicy.isEligible(song, contentKind: .spokenWord))
    }
}

@Suite("Song script sound cues")
struct SongScriptSoundCueTests {
    @Test("Each cue takes the strongest of its classifier labels")
    func labelsMerge() {
        let window = SongScriptCueWindow(start: 0, duration: 3) { label in
            ["snare_drum": 0.7, "drum": 0.2, "rapping": 0.5, "thunderstorm": 0.4][label]
        }
        #expect(window.values[SongScriptSoundCue.drums.rawValue] == 0.7)
        #expect(window.values[SongScriptSoundCue.singing.rawValue] == 0.5)
        #expect(window.values[SongScriptSoundCue.rain.rawValue] == 0.4)
        #expect(window.values[SongScriptSoundCue.thunder.rawValue] == 0.4)
        #expect(window.values[SongScriptSoundCue.guitar.rawValue] == 0)
    }

    @Test("Segments average the stronger half of their windows, or borrow the nearest window")
    func segmentAggregation() {
        func window(_ start: Double, drums: Double) -> SongScriptCueWindow {
            var values = [Double](repeating: 0, count: SongScriptSoundCue.allCases.count)
            values[SongScriptSoundCue.drums.rawValue] = drums
            return SongScriptCueWindow(start: start, duration: 3, values: values)
        }
        let windows = [window(0, drums: 0.9), window(3, drums: 0.8), window(6, drums: 0.1), window(9, drums: 0.0)]
        let data = SongScriptCueAggregator.segmentCues(windows: windows, ranges: [(0, 12), (20, 21)])
        let width = SongScriptSoundCue.allCases.count
        let first = Double(data[SongScriptSoundCue.drums.rawValue]) / 255
        #expect(abs(first - 0.85) < 0.01)
        let second = Double(data[width + SongScriptSoundCue.drums.rawValue]) / 255
        #expect(second < 0.01)
    }
}
