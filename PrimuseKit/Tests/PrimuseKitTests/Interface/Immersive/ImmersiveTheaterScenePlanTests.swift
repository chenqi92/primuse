import Foundation
import Testing
@testable import PrimuseKit

@Suite("Watercolor theater scene plan")
struct ImmersiveTheaterScenePlanTests {
    struct Cut: Equatable {
        var time: Double
        var segment: Int
        var look: ImmersiveTheaterLook
        var framing: ImmersiveTheaterFraming
        var atSegmentStart: Bool
    }

    /// 按 60 fps 推导演，判定层的位置用游标直接算。
    static func direct(_ timeline: SongScriptTimeline, seed: UInt64, lyric: (Double) -> ImmersiveTheaterLyricCue? = { _ in nil })
        -> [Cut] {
        var director = ImmersiveTheaterShotDirector(seed: seed)
        director.attachScript(timeline)
        var cursor = SongScriptCursor(timeline: timeline)
        var cuts: [Cut] = []
        let last = timeline.beatTimes.last ?? 0
        for frame in 0...Int(last * 60) {
            let time = Double(frame) / 60
            let position = cursor.advance(to: time)
            let segment = timeline.segments[position.segmentIndex]
            let cue = ImmersiveTheaterScriptCue(
                segmentIndex: position.segmentIndex, segmentCount: timeline.segments.count, group: segment.group,
                kind: segment.kind, energy: segment.energyLevel, beatIndex: position.beatIndex,
                beatInBar: position.beatInBar, barIndex: position.barIndex, crossedSegment: position.crossedSegment,
                crossedDownbeat: position.crossedDownbeat, tookOver: frame == 0
            )
            let line = lyric(time)
            guard let cut = director.update(
                playbackTime: time, lyric: line, hasLyrics: line != nil, beatIndex: position.alignedBeat,
                isBeat: position.crossedBeat, isStable: true, script: cue
            ) else { continue }
            cuts.append(Cut(
                time: time, segment: position.segmentIndex,
                look: ImmersiveTheaterLook(template: cut.shot.template, variant: cut.shot.variant),
                framing: cut.shot.framing, atSegmentStart: position.crossedSegment || frame == 0
            ))
        }
        return cuts
    }

    static func look(of segment: Int, in cuts: [Cut]) -> ImmersiveTheaterLook? {
        cuts.last { $0.segment == segment }?.look
    }

    @Test("Templates change only at segment starts and a repeated chorus returns to the same look")
    func changesAtBoundariesOnly() throws {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        for seed in [UInt64(1), 42, 0xDEAD_BEEF, 7_777] {
            let cuts = Self.direct(timeline, seed: seed)
            for (previous, next) in zip(cuts, cuts.dropFirst()) where previous.look != next.look {
                #expect(next.atSegmentStart)
            }
            let chorus = try #require(Self.look(of: 2, in: cuts))
            let verse = try #require(Self.look(of: 1, in: cuts))
            #expect(Self.look(of: 4, in: cuts) == chorus)
            #expect(Self.look(of: 3, in: cuts) == verse)
            #expect(chorus != verse)
            #expect(chorus.template != verse.template)
        }
    }

    @Test("Lyric lines inside a segment change the framing, never the template")
    func lyricsOnlyReframe() {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        let cuts = Self.direct(timeline, seed: 9) { time in
            let line = Int(time / 4)
            return ImmersiveTheaterLyricCue(id: line, text: line % 2 == 0 ? "今夜的月亮" : "下雨了", start: Double(line) * 4)
        }
        #expect(cuts.count > 12)
        for (previous, next) in zip(cuts, cuts.dropFirst()) where !next.atSegmentStart {
            #expect(previous.look == next.look)
            #expect(previous.framing != next.framing)
        }
    }

    @Test("The same seed and script give the same arrangement")
    func deterministic() {
        let timeline = SongScriptFixtures.timeline(SongScriptFixtures.popSong())
        #expect(Self.direct(timeline, seed: 31) == Self.direct(timeline, seed: 31))
    }

    @Test("Rain or thunder in a group's audio makes that group rainy")
    func rainCue() {
        let cues: [[SongScriptSoundCue: Double]] = [[:], [:], [.rain: 0.8], [:], [:], [:]]
        for seed in [UInt64(3), 5, 8] {
            let plan = ImmersiveTheaterScenePlan(
                timeline: SongScriptFixtures.timeline(SongScriptFixtures.popSong(cues: cues)), seed: seed
            )
            #expect(plan.groupLooks[2].template == .rain)
            #expect(plan.entries[2].look == plan.entries[4].look)
        }
    }

    @Test("Lyric imagery can recast a group at its first appearance, then the group is locked")
    func lyricRecastsOnce() throws {
        var plan = ImmersiveTheaterScenePlan(timeline: SongScriptFixtures.timeline(SongScriptFixtures.popSong()), seed: 11)
        let lines: [(String, ImmersiveTheaterTemplate)] = [("今夜的月亮", .night), ("雨一直下", .rain), ("春天的花开了", .flower)]
        let (text, template) = try #require(lines.first { $0.1 != plan.groupLooks[2].template })
        let recast = plan.observeSegmentStart(2, lyricText: text)
        #expect(recast)
        #expect(plan.groupLooks[2].template == template)
        #expect(plan.entries[2].look.template == template)
        #expect(plan.entries[4].look.template == template)
        let other = try #require(lines.first { $0.1 != template })
        let repeated = plan.observeSegmentStart(4, lyricText: other.0)
        #expect(!repeated)
        #expect(plan.groupLooks[2].template == template)
        // 第一段（前奏）已经走过：再说什么都不改。
        let passed = plan.observeSegmentStart(0, lyricText: other.0)
        #expect(!passed)
    }

    @Test("A short pre-chorus does not take the change away from the chorus after it")
    func shortSegmentDoesNotStealTheChange() {
        let script = SongScriptFixtures.script(sections: [
            .init(beats: 32, group: 0, kind: .verse), .init(beats: 8, group: 1, kind: .verse),
            .init(beats: 32, group: 2, kind: .chorus), .init(beats: 32, group: 0, kind: .verse),
            .init(beats: 8, group: 1, kind: .verse), .init(beats: 32, group: 2, kind: .chorus),
        ])
        let plan = ImmersiveTheaterScenePlan(timeline: SongScriptFixtures.timeline(script), seed: 4)
        #expect(plan.minimumHoldBars == 4)
        #expect(!plan.entries[1].changesLook)
        #expect(plan.entries[2].changesLook)
        #expect(plan.entries[2].look == plan.entries[5].look)
        #expect(plan.entries[2].look != plan.entries[0].look)
    }

    @Test("A long song holds each scene for at least eight bars")
    func holdsEightBars() {
        var sections: [SongScriptFixtures.Section] = []
        for index in 0..<12 {
            sections.append(.init(beats: index % 2 == 0 ? 32 : 16, group: index % 3, kind: index % 3 == 1 ? .chorus : .verse))
        }
        let plan = ImmersiveTheaterScenePlan(timeline: SongScriptFixtures.timeline(SongScriptFixtures.script(sections: sections)), seed: 2)
        #expect(plan.minimumHoldBars == 8)
        var lastChange = 0
        for (index, entry) in plan.entries.enumerated().dropFirst() where entry.changesLook {
            let start = sections[..<index].reduce(0) { $0 + $1.beats }
            #expect(start - lastChange >= 32)
            lastChange = start
        }
    }
}
