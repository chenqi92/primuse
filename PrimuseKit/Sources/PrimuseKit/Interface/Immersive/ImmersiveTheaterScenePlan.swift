import Foundation

/// 一个画面：模板加画法（3 × 2 = 6 种）。
public struct ImmersiveTheaterLook: Equatable, Sendable {
    public var template: ImmersiveTheaterTemplate
    public var variant: Int

    public init(template: ImmersiveTheaterTemplate, variant: Int) {
        self.template = template
        self.variant = variant
    }

    public var label: String { "\(template.rawValue) v\(variant)" }
}

/// 有剧本时导演层的段落计划：每个重复组用哪个画面，每一段换不换。
///
/// - 每组的画面在接上剧本时就定好：按种子洗三个模板得到轮换顺序；前奏和安静段偏夜空，主歌用轮换第一个，
///   副歌与 drop 用和主歌不同的那个，桥段用第三个，尾奏回到前奏那组的画面（首尾呼应）；组里有雨声或雷声就用雨夜；
///   共用一个模板的不同组错开画法。
/// - 一组第一次出现、走到它的起点时，若当前这句歌词里有夜、雨、花的意象（并且这组没有雨声），就改用对应的模板，
///   之后这组锁定，重复出现时回到同一个画面。拖动跳过了某组的第一次出现，这组就只按剧本定。
/// - 每段换不换模板：想要的画面和当前不同、离上次换模板满最少停留（8 小节，短歌放宽到 max(4, 总小节数 / 8)），
///   并且这一段自己够长（或是最后一段，或下一段想要同一个画面）。第三条防止几小节的副歌前导抢先换掉，
///   反倒让紧跟着的副歌被最少停留挡住。
/// - 同样的种子、剧本和（从头播时）歌词，得到同样的安排。
public struct ImmersiveTheaterScenePlan: Sendable {
    public struct Entry: Equatable, Sendable {
        public var look: ImmersiveTheaterLook
        /// 这一段起点换模板（否则沿用上一个画面，只换景别）。
        public var changesLook: Bool
        public var reason: String
    }

    public let seed: UInt64
    public let timeline: SongScriptTimeline
    public private(set) var groupLooks: [ImmersiveTheaterLook]
    /// 组的画面为什么这样定（日志用）。
    public private(set) var groupReasons: [String]
    public private(set) var locked: [Bool]
    public private(set) var entries: [Entry]
    public let minimumHoldBars: Int
    private let firstSegmentOfGroup: [Int]
    private let rainyGroups: [Bool]

    public init(timeline: SongScriptTimeline, seed: UInt64) {
        self.seed = seed
        self.timeline = timeline
        let script = timeline.script
        let segments = script.segments
        let groupCount = (segments.map(\.group).max() ?? 0) + 1
        var first = [Int](repeating: 0, count: groupCount)
        var seen = [Bool](repeating: false, count: groupCount)
        var kinds = [[SongScriptSectionKind]](repeating: [], count: groupCount)
        var rainy = [Bool](repeating: false, count: groupCount)
        for (index, segment) in segments.enumerated() {
            if !seen[segment.group] {
                seen[segment.group] = true
                first[segment.group] = index
            }
            kinds[segment.group].append(segment.kind)
            if script.has(.rain, segment: index) == true || script.has(.thunder, segment: index) == true {
                rainy[segment.group] = true
            }
        }
        firstSegmentOfGroup = first
        rainyGroups = rainy
        let totalBars = max(1, timeline.beatTimes.count / max(script.beatsPerBar, 1))
        minimumHoldBars = totalBars < 64 ? max(4, totalBars / 8) : 8

        var random = ImmersiveRandom(seed: seed ^ 0x5CE1_E5CE_1E5C_E1E5)
        var rotation = ImmersiveTheaterTemplate.allCases
        ImmersiveTheaterCast.shuffle(&rotation, random: &random)
        var looks: [ImmersiveTheaterLook] = []
        var reasons: [String] = []
        var verseTemplate: ImmersiveTheaterTemplate?
        var introLook: ImmersiveTheaterLook?
        let order = (0..<groupCount).sorted { first[$0] < first[$1] }
        var assigned = [ImmersiveTheaterLook?](repeating: nil, count: groupCount)
        var assignedReasons = [String](repeating: "", count: groupCount)
        for group in order {
            let kind = Self.dominantKind(kinds[group])
            var template: ImmersiveTheaterTemplate
            var reason: String
            if rainy[group] {
                template = .rain
                reason = "rain or thunder cue"
            } else {
                switch kind {
                case .intro, .breakdown:
                    template = .night
                    reason = "\(kind.rawValue) prefers night"
                case .verse:
                    template = verseTemplate ?? rotation[0]
                    reason = "verse takes rotation"
                case .chorus, .drop:
                    template = rotation.first { $0 != (verseTemplate ?? rotation[0]) } ?? rotation[1]
                    reason = "\(kind.rawValue) differs from verse"
                case .bridge:
                    template = rotation[2]
                    reason = "bridge takes third template"
                case .outro:
                    template = introLook?.template ?? rotation[0]
                    reason = introLook == nil ? "outro takes rotation" : "outro echoes intro"
                }
            }
            if kind == .verse, verseTemplate == nil { verseTemplate = template }
            var look = ImmersiveTheaterLook(template: template, variant: Self.freeVariant(
                for: template, taken: assigned.compactMap { $0 }, seed: seed, group: group
            ))
            if kind == .outro, !rainy[group], let introLook { look = introLook }
            if kind == .intro, introLook == nil { introLook = look }
            assigned[group] = look
            assignedReasons[group] = reason
        }
        for group in 0..<groupCount {
            looks.append(assigned[group] ?? ImmersiveTheaterLook(template: rotation[0], variant: 0))
            reasons.append(assignedReasons[group])
        }
        groupLooks = looks
        groupReasons = reasons
        locked = [Bool](repeating: false, count: groupCount)
        entries = []
        entries = computeEntries()
    }

    /// 走到第 `segment` 段的起点：这组第一次出现时按歌词意象改判一次，然后锁定。返回计划有没有变。
    @discardableResult
    public mutating func observeSegmentStart(_ segment: Int, lyricText: String?) -> Bool {
        let segments = timeline.script.segments
        guard segments.indices.contains(segment) else { return false }
        let group = segments[segment].group
        var changed = false
        if !locked[group], firstSegmentOfGroup[group] == segment, !rainyGroups[group],
           let text = lyricText, let template = ImmersiveTheaterKeywords.template(in: text),
           template != groupLooks[group].template {
            let others = groupLooks.enumerated().filter { $0.offset != group }.map(\.element)
            groupLooks[group] = ImmersiveTheaterLook(
                template: template,
                variant: Self.freeVariant(for: template, taken: others, seed: seed, group: group)
            )
            groupReasons[group] = "lyric imagery at first appearance"
            entries = computeEntries()
            changed = true
        }
        // 走到过的段，它们的组都锁定（包括拖动跳过去的那些更早的组）。
        for index in 0...segment { locked[segments[index].group] = true }
        return changed
    }

    /// 锁定 `segment` 之前（不含）出现过的组：接手或拖动时用，跳过的第一次出现不再改判。
    public mutating func lockGroups(before segment: Int) {
        let segments = timeline.script.segments
        for index in 0..<min(max(segment, 0), segments.count) { locked[segments[index].group] = true }
    }

    func computeEntries() -> [Entry] {
        let script = timeline.script
        let segments = script.segments
        let bar = max(script.beatsPerBar, 1)
        var result: [Entry] = []
        guard let opening = segments.first else { return result }
        var current = groupLooks[opening.group]
        var lastChange = opening.startBeat
        result.append(Entry(look: current, changesLook: true, reason: "opening, \(groupReasons[opening.group])"))
        for index in 1..<segments.count {
            let segment = segments[index]
            let desired = groupLooks[segment.group]
            guard desired != current else {
                result.append(Entry(look: current, changesLook: false, reason: "same look"))
                continue
            }
            let barsSince = (segment.startBeat - lastChange) / bar
            let ownBars = segment.beatCount / bar
            let nextWantsSame = index + 1 < segments.count && groupLooks[segments[index + 1].group] == desired
            let longEnough = ownBars >= minimumHoldBars || index == segments.count - 1 || nextWantsSame
            if barsSince >= minimumHoldBars, longEnough {
                current = desired
                lastChange = segment.startBeat
                let repeatOf = firstSegmentOfGroup[segment.group] < index ? "repeat of group \(segment.group)" : nil
                result.append(Entry(look: current, changesLook: true,
                                    reason: repeatOf ?? groupReasons[segment.group]))
            } else if barsSince < minimumHoldBars {
                result.append(Entry(look: current, changesLook: false,
                                    reason: "hold \(barsSince) of \(minimumHoldBars) bars"))
            } else {
                result.append(Entry(look: current, changesLook: false,
                                    reason: "short segment (\(ownBars) bars)"))
            }
        }
        return result
    }

    static func dominantKind(_ kinds: [SongScriptSectionKind]) -> SongScriptSectionKind {
        var counts: [SongScriptSectionKind: Int] = [:]
        for kind in kinds { counts[kind, default: 0] += 1 }
        return kinds.first { counts[$0] == counts.values.max() } ?? .verse
    }

    /// 这个模板下还没被别的组占用的画法；都占了按种子挑。
    static func freeVariant(
        for template: ImmersiveTheaterTemplate,
        taken: [ImmersiveTheaterLook],
        seed: UInt64,
        group: Int
    ) -> Int {
        var random = ImmersiveRandom(seed: seed ^ (UInt64(truncatingIfNeeded: group + 1) &* 0xA24B_AED4_963E_E407))
        let preferred = Int(random.unit() * 2) % 2
        let used = Set(taken.filter { $0.template == template }.map(\.variant))
        if !used.contains(preferred) { return preferred }
        if !used.contains(1 - preferred) { return 1 - preferred }
        return preferred
    }
}
