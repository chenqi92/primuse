import Foundation

// 「水彩小剧场」的导演层：一个镜头配一句歌词（隔不到 3 秒的合并），没有歌词时每 8 小节（32 拍）换一次，
// 拍子不稳时每 16 秒。歌词里有月、夜、雨、花这些字就挑对应的场景，否则按种子轮换；景别和转场也按种子挑。
// 有整首歌的剧本并且判定层已经接手时，改按段落计划（`ImmersiveTheaterScenePlan`）：模板只在段落起点换，
// 同一重复组同一个画面；段内按歌词或每 8 小节只换景别。

/// 三个场景模板。
public enum ImmersiveTheaterTemplate: String, CaseIterable, Sendable {
    /// 夜空：月亮、星星、山丘。
    case night
    /// 雨夜：街灯、雨丝、水洼。
    case rain
    /// 花田：太阳、花、飘落的花瓣。
    case flower

    /// 画面整体是亮的（花田）：歌词换深色字、浅色水彩带。
    public var isLight: Bool { self == .flower }
}

/// 景别：放大多少、镜头中心往哪偏（按 1600×900 的舞台单位，宽画面以外按比例换算）。
public enum ImmersiveTheaterFraming: String, CaseIterable, Sendable {
    case wide
    case lead
    case low
    case sideLeft
    case sideRight

    public var zoom: Double {
        switch self {
        case .wide: 1.0
        case .lead: 1.24
        case .low: 1.08
        case .sideLeft, .sideRight: 1.18
        }
    }

    public var offsetX: Double {
        switch self {
        case .sideLeft: -260
        case .sideRight: 260
        default: 0
        }
    }

    public var offsetY: Double {
        switch self {
        case .wide: 0
        case .lead: 40
        case .low: -50
        case .sideLeft, .sideRight: 30
        }
    }
}

/// 换镜头的转场：笔刷擦过去，或者圆形收拢再张开。
public enum ImmersiveTheaterTransition: String, CaseIterable, Sendable {
    case brush
    case iris

    public var duration: TimeInterval { self == .iris ? 1.0 : 0.9 }
}

/// 一个镜头。
public struct ImmersiveTheaterShot: Equatable, Sendable {
    /// 这首歌里的第几个镜头。
    public var index: Int
    public var template: ImmersiveTheaterTemplate
    /// 同一个场景的两种画法，连着两次同一个场景时换另一种。
    public var variant: Int
    public var framing: ImmersiveTheaterFraming
    public var transition: ImmersiveTheaterTransition
    /// 按歌词里的关键词挑的场景。
    public var chosenByLyric: Bool

    public init(
        index: Int,
        template: ImmersiveTheaterTemplate,
        variant: Int,
        framing: ImmersiveTheaterFraming,
        transition: ImmersiveTheaterTransition,
        chosenByLyric: Bool
    ) {
        self.index = index
        self.template = template
        self.variant = variant
        self.framing = framing
        self.transition = transition
        self.chosenByLyric = chosenByLyric
    }
}

/// 每个镜头怎么拍：只看种子、第几个镜头、这句歌词和上一个镜头，同样的输入每次一样。
public struct ImmersiveTheaterShotPlanner: Sendable {
    public let seed: UInt64
    /// 没有关键词时三个场景的轮换顺序（按种子洗过）。
    public let rotation: [ImmersiveTheaterTemplate]

    public init(seed: UInt64) {
        self.seed = seed
        var random = ImmersiveRandom(seed: seed ^ 0x5CE1_E5CE_1E5C_E1E5)
        var templates = ImmersiveTheaterTemplate.allCases
        ImmersiveTheaterCast.shuffle(&templates, random: &random)
        rotation = templates
    }

    public func shot(index: Int, lyricText: String?, previous: ImmersiveTheaterShot?) -> ImmersiveTheaterShot {
        var random = ImmersiveRandom(seed: seed ^ (UInt64(truncatingIfNeeded: index + 1) &* 0x9E37_79B9_7F4A_7C15))
        let byWord = lyricText.flatMap { ImmersiveTheaterKeywords.template(in: $0) }
        var template: ImmersiveTheaterTemplate
        if let byWord {
            template = byWord
        } else {
            let count = rotation.count
            template = rotation[((index % count) + count) % count]
            if let previous, previous.template == template {
                template = rotation[(((index + 1) % count) + count) % count]
            }
        }
        var variant = Int(random.unit() * 2) % 2
        if let previous, previous.template == template, previous.variant == variant {
            variant = 1 - variant
        }
        let framings: [ImmersiveTheaterFraming] = [.wide, .wide, .lead, .low, .sideLeft, .sideRight]
        let pick = min(Int(random.unit() * Double(framings.count)), framings.count - 1)
        let framing: ImmersiveTheaterFraming = index == 0 ? ImmersiveTheaterFraming.wide : framings[pick]
        let transition: ImmersiveTheaterTransition = random.unit() < 0.6 ? .brush : .iris
        return ImmersiveTheaterShot(
            index: index,
            template: template,
            variant: variant,
            framing: framing,
            transition: transition,
            chosenByLyric: byWord != nil
        )
    }
}

/// 一次换镜头。`immediate` 时直接换（第一个镜头、拖了进度），不走转场。
public struct ImmersiveTheaterCut: Equatable, Sendable {
    public var shot: ImmersiveTheaterShot
    public var immediate: Bool
    /// 按剧本换的镜头：为什么这样换（日志用）；没有剧本时为 nil。
    public var reason: String?

    public init(shot: ImmersiveTheaterShot, immediate: Bool, reason: String? = nil) {
        self.shot = shot
        self.immediate = immediate
        self.reason = reason
    }
}

/// 什么时候换镜头。每首歌一份。
public struct ImmersiveTheaterShotDirector: Sendable {
    /// 两句歌词隔不到这么久，就并在同一个镜头里。
    public static let minimumLyricShot: TimeInterval = 3
    /// 没有歌词时，拍子稳就每这么多拍换一次。
    public static let beatsPerShot = 32
    /// 拍子不稳时每这么多秒换一次。
    public static let secondsPerShot: TimeInterval = 16

    public let planner: ImmersiveTheaterShotPlanner
    public private(set) var current: ImmersiveTheaterShot?
    /// 有剧本时的段落计划。
    public private(set) var plan: ImmersiveTheaterScenePlan?
    private var lastCutTime: TimeInterval = 0
    private var lastPlaybackTime: TimeInterval?
    private var lastLyricID: Int?
    private var beatsAtCut = 0

    public init(seed: UInt64) {
        planner = ImmersiveTheaterShotPlanner(seed: seed)
    }

    /// 走一帧，要换镜头时返回这次换成什么。
    public mutating func update(
        playbackTime t: TimeInterval,
        lyric: ImmersiveTheaterLyricCue?,
        hasLyrics: Bool,
        beatIndex: Int,
        isBeat: Bool,
        isStable: Bool,
        script: ImmersiveTheaterScriptCue? = nil
    ) -> ImmersiveTheaterCut? {
        defer { lastPlaybackTime = t }
        let lyricText = lyric.flatMap { cue -> String? in
            let trimmed = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let script, plan != nil {
            return scriptUpdate(at: t, lyric: lyric, lyricText: lyricText, hasLyrics: hasLyrics,
                                beatIndex: beatIndex, script: script)
        }
        guard let current else {
            return cut(index: 0, text: lyricText, lyricID: lyric?.id, at: t, beatIndex: beatIndex, immediate: true)
        }
        // 拖了进度：直接换到新镜头，不走转场。
        if let lastPlaybackTime, t < lastPlaybackTime - 1 || t > lastPlaybackTime + 3 {
            return cut(index: current.index + 1, text: lyricText, lyricID: lyric?.id, at: t, beatIndex: beatIndex, immediate: true)
        }
        if hasLyrics {
            guard let lyric, lyricText != nil, lyric.id != lastLyricID else { return nil }
            // 换句了：离上一次换镜头不到 3 秒就并进这个镜头。
            guard t - lastCutTime >= Self.minimumLyricShot else {
                lastLyricID = lyric.id
                return nil
            }
            return cut(index: current.index + 1, text: lyricText, lyricID: lyric.id, at: t, beatIndex: beatIndex, immediate: false)
        }
        let byBeats = isStable && beatIndex - beatsAtCut >= Self.beatsPerShot && isBeat
        let byTime = !isStable && t - lastCutTime > Self.secondsPerShot
        guard byBeats || byTime else { return nil }
        return cut(index: current.index + 1, text: nil, lyricID: nil, at: t, beatIndex: beatIndex, immediate: false)
    }

    private mutating func cut(
        index: Int,
        text: String?,
        lyricID: Int?,
        at t: TimeInterval,
        beatIndex: Int,
        immediate: Bool
    ) -> ImmersiveTheaterCut {
        let shot = planner.shot(index: index, lyricText: text, previous: current)
        current = shot
        lastCutTime = t
        lastLyricID = lyricID
        beatsAtCut = beatIndex
        return ImmersiveTheaterCut(shot: shot, immediate: immediate)
    }
}

// MARK: - 按剧本换场

public extension ImmersiveTheaterShotDirector {
    /// 交给导演一份剧本：马上按种子算好段落计划；判定层接手以后（`script` 不为 nil）才按它换场。
    mutating func attachScript(_ timeline: SongScriptTimeline?) {
        guard timeline?.identity != plan?.timeline.identity || (timeline == nil) != (plan == nil) else { return }
        plan = timeline.map { ImmersiveTheaterScenePlan(timeline: $0, seed: planner.seed) }
    }

    /// 计划里 `segment` 之后第一个和眼下不同的画面（预先画背景用）。
    func nextPlannedLook(after segment: Int) -> ImmersiveTheaterLook? {
        guard let plan, let current else { return nil }
        let now = ImmersiveTheaterLook(template: current.template, variant: current.variant)
        return plan.entries.dropFirst(segment + 1).first { $0.changesLook && $0.look != now }?.look
    }
}

extension ImmersiveTheaterShotDirector {
    /// 剧本模式：模板只在段落起点换（按计划），段内按歌词换句（满 3 秒）或每 8 小节只换景别；拖动直接切到计划里的画面。
    mutating func scriptUpdate(
        at t: TimeInterval,
        lyric: ImmersiveTheaterLyricCue?,
        lyricText: String?,
        hasLyrics: Bool,
        beatIndex: Int,
        script: ImmersiveTheaterScriptCue
    ) -> ImmersiveTheaterCut? {
        guard var plan, plan.entries.indices.contains(script.segmentIndex) else { return nil }
        defer { self.plan = plan }
        let segment = script.segmentIndex
        let label = "segment \(segment + 1)/\(script.segmentCount) group \(script.group) \(script.kind.rawValue)"
        let jumped = lastPlaybackTime.map { t < $0 - 1 || t > $0 + 3 } ?? false
        guard let current else {
            plan.lockGroups(before: segment + 1)
            let look = plan.entries[segment].look
            return scriptCut(look: look, framing: .wide, at: t, beatIndex: beatIndex, lyricID: lyric?.id,
                             immediate: true, reason: "\(label) -> \(look.label) (opening)")
        }
        let shown = ImmersiveTheaterLook(template: current.template, variant: current.variant)
        if jumped {
            plan.lockGroups(before: segment + 1)
            let look = plan.entries[segment].look
            return scriptCut(look: look, framing: look == shown ? current.framing : .wide, at: t, beatIndex: beatIndex,
                             lyricID: lyric?.id, immediate: true, reason: "\(label) -> \(look.label) (seek)")
        }
        if script.crossedSegment {
            plan.lockGroups(before: segment)
            // 这组第一次出现时，刚起头（两秒内开始）的这句歌词可以改判它的模板。
            let fresh = lyric.flatMap { cue in t - cue.start < 2 && cue.isActive(at: t) ? lyricText : nil }
            plan.observeSegmentStart(segment, lyricText: fresh)
            let entry = plan.entries[segment]
            if entry.look != shown {
                let why = entry.changesLook ? entry.reason : "back to plan"
                return scriptCut(look: entry.look, framing: .wide, at: t, beatIndex: beatIndex, lyricID: lyric?.id,
                                 immediate: false, reason: "\(label) -> \(entry.look.label) (\(why))")
            }
            return framingCut(from: current, at: t, beatIndex: beatIndex, lyricID: lyric?.id,
                              reason: "\(label) -> keep \(shown.label) (\(entry.reason))")
        }
        if script.tookOver {
            // 在强拍上接手：模板等下一个段落起点再换。
            plan.lockGroups(before: segment + 1)
            return nil
        }
        if hasLyrics {
            guard let lyric, lyricText != nil, lyric.id != lastLyricID else { return nil }
            guard t - lastCutTime >= Self.minimumLyricShot else {
                lastLyricID = lyric.id
                return nil
            }
            return framingCut(from: current, at: t, beatIndex: beatIndex, lyricID: lyric.id, reason: nil)
        }
        guard script.crossedDownbeat, beatIndex - beatsAtCut >= Self.beatsPerShot else { return nil }
        return framingCut(from: current, at: t, beatIndex: beatIndex, lyricID: nil, reason: nil)
    }

    private mutating func scriptCut(
        look: ImmersiveTheaterLook,
        framing: ImmersiveTheaterFraming,
        at t: TimeInterval,
        beatIndex: Int,
        lyricID: Int?,
        immediate: Bool,
        reason: String
    ) -> ImmersiveTheaterCut {
        let index = (current?.index ?? -1) + 1
        var random = ImmersiveRandom(seed: planner.seed ^ (UInt64(truncatingIfNeeded: index + 1) &* 0xD6E8_FEB8_6659_FD93))
        let shot = ImmersiveTheaterShot(
            index: index,
            template: look.template,
            variant: look.variant,
            framing: framing,
            transition: random.unit() < 0.6 ? .brush : .iris,
            chosenByLyric: reason.contains("lyric")
        )
        current = shot
        lastCutTime = t
        lastLyricID = lyricID
        beatsAtCut = beatIndex
        return ImmersiveTheaterCut(shot: shot, immediate: immediate, reason: reason)
    }

    /// 同一个画面换个景别：背景不变，镜头推过去。
    private mutating func framingCut(
        from shot: ImmersiveTheaterShot,
        at t: TimeInterval,
        beatIndex: Int,
        lyricID: Int?,
        reason: String?
    ) -> ImmersiveTheaterCut {
        let index = shot.index + 1
        var random = ImmersiveRandom(seed: planner.seed ^ (UInt64(truncatingIfNeeded: index + 1) &* 0x9E37_79B9_7F4A_7C15))
        let choices = ImmersiveTheaterFraming.allCases.filter { $0 != shot.framing }
        let framing = choices[min(Int(random.unit() * Double(choices.count)), choices.count - 1)]
        var next = shot
        next.index = index
        next.framing = framing
        current = next
        lastCutTime = t
        lastLyricID = lyricID
        beatsAtCut = beatIndex
        return ImmersiveTheaterCut(shot: next, immediate: false, reason: reason)
    }
}
