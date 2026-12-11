import Foundation

// 判定层的「剧本优先，实时补充」：整首歌的剧本（`SongScriptTimeline`）接手以后，在实时那套判定的最后覆盖
// 律动、拍号与拍内相位、能量走向、响度、情绪（只在段落边界换）、音色和角色；起音余辉、嘴型、低音这些小动作
// 照旧用实时频谱。没有剧本时这一层什么都不做，判定层和原来逐位相同。
//
// 剧本到得晚（播到一半才分析完）时先挂起，下一个段落起点接手；下一段远于 8 小节就在下一个强拍接手，
// 不当场跳。刚开始播（或舞台刚起来）就拿到的直接接手；挂起时拖了进度也直接接手。

/// 剧本在判定层里的位置：导演层按它换场，宿主按它写日志。
public struct ImmersiveTheaterScriptCue: Equatable, Sendable {
    public var segmentIndex: Int
    public var segmentCount: Int
    public var group: Int
    public var kind: SongScriptSectionKind
    public var energy: Double
    /// 剧本里的拍号（不是给表演层的补齐拍号）。
    public var beatIndex: Int
    public var beatInBar: Int
    public var barIndex: Int
    public var crossedSegment: Bool
    public var crossedDownbeat: Bool
    /// 这一帧刚接手。
    public var tookOver: Bool

    public init(
        segmentIndex: Int,
        segmentCount: Int,
        group: Int,
        kind: SongScriptSectionKind,
        energy: Double,
        beatIndex: Int,
        beatInBar: Int,
        barIndex: Int,
        crossedSegment: Bool,
        crossedDownbeat: Bool,
        tookOver: Bool
    ) {
        self.segmentIndex = segmentIndex
        self.segmentCount = segmentCount
        self.group = group
        self.kind = kind
        self.energy = energy
        self.beatIndex = beatIndex
        self.beatInBar = beatInBar
        self.barIndex = barIndex
        self.crossedSegment = crossedSegment
        self.crossedDownbeat = crossedDownbeat
        self.tookOver = tookOver
    }
}

/// 实时那套判定里，剧本层要借用的几个量。
struct ImmersiveTheaterRealtimeHints {
    var singing: Bool
    var electronic: Bool
    var highBand: Double
}

public struct ImmersiveTheaterScriptLayer: Sendable {
    /// 这一段有没有人在唱：`unknown` 是没有剧本标签，按实时猜。
    public enum Voice: Sendable {
        case unknown
        case absent
        case present
    }

    enum Phase: Sendable {
        case idle
        case pending
        case active
    }

    /// 高潮段之后的头几拍是「高潮刚过」，不超过 3.5 秒。
    static let cooldownBeats = 8
    static let cooldownLongest: TimeInterval = 3.5
    /// 安静段的头两小节定格张望，不超过 3 秒。
    static let quietBars = 2
    static let quietLongest: TimeInterval = 3
    /// 尾奏最后这么久、响度又低时打盹。
    static let endingWindow: TimeInterval = 6
    /// 下一段起点远于这么多小节，就不等它，在下一个强拍接手。
    static let takeoverBarsLimit = 8
    /// 舞台起来不到这么久就拿到剧本：直接接手。
    static let freshWindow: TimeInterval = 1.5

    private(set) var timeline: SongScriptTimeline?
    private var cursor: SongScriptCursor?
    private(set) var phase = Phase.idle
    private(set) var position: SongScriptPosition?
    private(set) var voice = Voice.unknown
    private var firstClock: TimeInterval?
    private var attachedClock: TimeInterval?
    private var lastPlaybackTime: TimeInterval?
    private var lastClock: TimeInterval?
    private var jumped = false
    private var tookOver = false
    private var beatOffset = 0
    private var groove = ImmersiveTheaterGroove.mid
    private var mood = ImmersiveTheaterMood.neutral
    private var loudness = 0.0

    public init() {}

    var isActive: Bool { phase == .active }

    mutating func attach(_ timeline: SongScriptTimeline?) {
        guard timeline?.identity != self.timeline?.identity || (timeline == nil) != (self.timeline == nil) else {
            return
        }
        self.timeline = timeline
        cursor = timeline.map { SongScriptCursor(timeline: $0) }
        phase = timeline == nil ? .idle : .pending
        position = nil
        voice = .unknown
        attachedClock = nil
        tookOver = false
    }

    /// 每帧最先调用：推进游标、决定接不接手、给出这一段的人声标签。
    mutating func advance(playbackTime time: TimeInterval, clock: TimeInterval) {
        if firstClock == nil { firstClock = clock }
        jumped = lastPlaybackTime.map { time < $0 - 1 || time > $0 + SongScriptCursor.jumpThreshold } ?? false
        lastPlaybackTime = time
        tookOver = false
        guard var cursor, let timeline else {
            voice = .unknown
            return
        }
        let next = cursor.advance(to: time)
        self.cursor = cursor
        position = next
        if phase == .pending {
            let attached = attachedClock ?? clock
            attachedClock = attached
            let fresh = attached - (firstClock ?? attached) <= Self.freshWindow || time <= 1
            let far = (next.beatsToNextSegment ?? .max) > Self.takeoverBarsLimit * timeline.beatsPerBar
            if fresh || jumped || next.crossedSegment || (next.crossedDownbeat && far) {
                phase = .active
                tookOver = true
            }
        }
        if phase == .active, let singing = timeline.script.has(.singing, segment: next.segmentIndex) {
            voice = singing ? .present : .absent
        } else {
            voice = .unknown
        }
    }

    /// 每帧最后调用：在实时判定的结果上覆盖剧本管的那些量。
    mutating func apply(
        to state: inout ImmersiveTheaterState,
        input: ImmersiveTheaterInput,
        hints: ImmersiveTheaterRealtimeHints
    ) {
        guard phase == .active, let timeline, let position else {
            state.script = nil
            return
        }
        let script = timeline.script
        let time = input.playbackTime
        let segment = script.segments[position.segmentIndex]
        let dt = lastClock.map { min(max(input.time - $0, 0), 0.25) } ?? 0
        lastClock = input.time
        let entering = tookOver || jumped || position.crossedSegment

        if script.beatsReliable {
            if tookOver {
                let gap = state.beatIndex - position.alignedBeat
                beatOffset = gap > 0 ? (gap + 3) / 4 * 4 : 0
            }
            state.beatIndex = position.alignedBeat + beatOffset
            state.beatPhase = position.beatPhase
            state.beatPeriod = position.beatPeriod
            state.beatsPerMinute = script.tempo
            state.events.beat = input.isPlaying && position.crossedBeat
            state.stability = segment.clarityLevel
        }

        loudness += (position.loudness - loudness) * (tookOver || jumped || dt <= 0 ? 1 : 1 - exp(-dt / 0.25))
        state.intensity = loudness

        let arc = arcAt(position, timeline: timeline, time: time)
        state.arcEnter = arc.arc != state.arc
        state.arc = arc.arc
        state.arcTime = max(0, time - arc.since)
        state.buildProgress = arc.arc == .build ? position.buildProgress ?? 0 : 0

        if entering {
            if tookOver { groove = state.groove }
            if script.beatsReliable {
                groove = ImmersiveTheaterConductor.groove(
                    current: groove,
                    beatsPerMinute: script.tempo,
                    stability: segment.clarityLevel,
                    onsetRate: segment.onsetsPerBeat * script.tempo / 60,
                    intensity: segment.energyLevel,
                    isLocked: true
                )
            }
            mood = state.mood
        }
        if script.beatsReliable { state.groove = groove }
        state.mood = mood

        let instrumental = state.intensity > 0.3 && state.stability > 0.3
        switch voice {
        case .present: state.timbre = hints.singing ? .vocal : (instrumental ? .instrumental : .none)
        case .absent: state.timbre = instrumental ? .instrumental : .none
        case .unknown: if state.timbre != .vocal { state.timbre = instrumental ? .instrumental : .none }
        }

        state.roles = ImmersiveTheaterRoles.resolve(
            for: state, highBand: hints.highBand, electronic: hints.electronic,
            gates: gates(script: script, segment: position.segmentIndex)
        )
        state.script = ImmersiveTheaterScriptCue(
            segmentIndex: position.segmentIndex,
            segmentCount: script.segments.count,
            group: segment.group,
            kind: segment.kind,
            energy: segment.energyLevel,
            beatIndex: position.beatIndex,
            beatInBar: position.beatInBar,
            barIndex: position.barIndex,
            crossedSegment: position.crossedSegment,
            crossedDownbeat: position.crossedDownbeat,
            tookOver: tookOver
        )
    }

    func gates(script: SongScript, segment: Int) -> ImmersiveTheaterRoleGates? {
        guard let drums = script.has(.drums, segment: segment),
              let guitar = script.has(.guitar, segment: segment),
              let synth = script.has(.synth, segment: segment) else { return nil }
        return ImmersiveTheaterRoleGates(drums: drums, guitar: guitar, synth: synth)
    }

    /// 能量走向按位置直接算，拖动以后立刻对：
    /// 高潮段里是高潮（正好从段首强拍进）；蓄力区间是蓄力；高潮段后的头 8 拍（不超过 3.5 秒）是高潮刚过；
    /// 安静段的头两小节（不超过 3 秒）定格张望；安静的前奏、尾奏最后几秒打盹；其余正常。
    /// `since` 是这个走向从哪一刻开始（播放进度）。
    func arcAt(
        _ position: SongScriptPosition,
        timeline: SongScriptTimeline,
        time: TimeInterval
    ) -> (arc: ImmersiveTheaterArc, since: TimeInterval) {
        let script = timeline.script
        let times = timeline.beatTimes
        let index = position.segmentIndex
        let segment = script.segments[index]
        let beat = max(position.beatIndex, 0)
        let start = times[min(segment.startBeat, times.count - 1)]
        if timeline.climaxSegments[index] { return (.climax, start) }
        if position.buildProgress != nil, let ahead = position.beatsToNextClimax, ahead > 0,
           let climax = timeline.climaxes.first(where: { $0.start == position.beatIndex + ahead }) {
            return (.build, times[min(max(climax.buildStart, 0), times.count - 1)])
        }
        if index > 0, timeline.climaxSegments[index - 1],
           beat - segment.startBeat < Self.cooldownBeats, time - start < Self.cooldownLongest {
            return (.cooldown, start)
        }
        if segment.kind == .breakdown, beat - segment.startBeat < Self.quietBars * script.beatsPerBar,
           time - start < Self.quietLongest {
            return (.quiet, start)
        }
        if segment.kind == .intro, segment.energyLevel <= 0.5 { return (.intro, start) }
        if index == script.segments.count - 1, segment.kind == .outro,
           script.endTime - time < Self.endingWindow, position.loudness < 0.3 {
            return (.intro, max(start, script.endTime - Self.endingWindow))
        }
        return (.normal, start)
    }
}

public extension ImmersiveTheaterConductor {
    /// 交给判定层一份剧本。换歌时判定层整个重建，不用清；同一份重复交没有影响。
    mutating func attachScript(_ timeline: SongScriptTimeline?) {
        scriptLayer.attach(timeline)
    }

    /// 剧本已经接手。
    var scriptIsActive: Bool { scriptLayer.isActive }
}
