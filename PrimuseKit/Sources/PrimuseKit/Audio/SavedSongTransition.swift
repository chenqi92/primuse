import Foundation

// MARK: - 模型

/// 用户给「这一首接那一首」存下的过渡(#519 第二步)。按一对有先后的歌存:同一对只有一份,再存就换掉;
/// 同一首歌后面可以接不同的歌,各存一份。
///
/// 时间都是各自歌曲自己的时间(文件的时间轴,CUE 分轨从分轨开头算),和播放器的进度、歌词读的是同一条。
/// A 里的混合起点存成从头算起的时间,不存「离结尾几秒」:同一首歌换了设备或来源时长度常差一点
/// (结尾静音不一样、标签里的时长是估出来的),从头算时用户挑的那一句还在原处,离结尾算就会跟着时长漂。
public struct SavedSongTransition: Codable, Hashable, Sendable {
    /// 混合在 A 里开始的位置。
    public var blendStart: TimeInterval
    /// B 从哪里开始放。
    public var incomingStart: TimeInterval
    /// 混合多长;A 放到 `blendStart + blendLength` 为止,后面的不再放。
    public var blendLength: TimeInterval
    public var curve: SavedTransitionCurve

    public init(
        blendStart: TimeInterval,
        incomingStart: TimeInterval = 0,
        blendLength: TimeInterval,
        curve: SavedTransitionCurve = .smooth
    ) {
        self.blendStart = blendStart
        self.incomingStart = incomingStart
        self.blendLength = blendLength
        self.curve = curve
    }

    private enum CodingKeys: String, CodingKey {
        case blendStart = "s"
        case incomingStart = "i"
        case blendLength = "l"
        case curve = "c"
    }
}

/// 编辑器里能选的几种曲线,都由现成的 `TransitionCurve` 组成。
public enum SavedTransitionCurve: String, Codable, CaseIterable, Sendable {
    /// 等功率:A 淡出、B 淡入,整体响度不掉。
    case smooth
    /// 两边都按直线变。
    case linear
    /// B 淡入,A 基本保持原音量,只在最后一小段收掉(不在歌曲中间原音量硬切)。
    case fadeInOnly
    /// A 淡出,B 很快就到原音量(开头一小段淡入,不在歌曲中间原音量硬起)。
    case fadeOutOnly

    /// 「只淡入」「只淡出」那一头收掉、起来用的那一小段占混合的多少:0.5 秒的混合也有 75 毫秒,听不出咔哒。
    static let edgeFraction = 0.15

    /// 新版本加了这里没有的曲线时按等功率读,不让整份记录读不出来。
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .smooth
    }

    public var curves: TransitionCurvePair {
        switch self {
        case .smooth: .equalPower
        case .linear: TransitionCurvePair(outgoing: .linearOut, incoming: .linearIn)
        case .fadeInOnly: TransitionCurvePair(outgoing: .equalPowerOutLate(fraction: Self.edgeFraction), incoming: .equalPowerIn)
        case .fadeOutOnly: TransitionCurvePair(outgoing: .equalPowerOut, incoming: .equalPowerInWithin(fraction: Self.edgeFraction))
        }
    }
}

/// 过渡一头的歌。别的设备上同一个文件的 `Song.id` 不一样(里面带着按设备生成的音乐源 id),
/// 所以还记下歌名、艺人和整首的长度,用来在那边认出它;认法和播放时间段同步的一样
/// (`SongPlaybackRangeSyncPolicy.matchKey` 加时长容差)。
public struct SavedTransitionSong: Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var artist: String
    public var duration: TimeInterval

    public init(id: String, title: String, artist: String, duration: TimeInterval) {
        self.id = id
        self.title = title
        self.artist = artist
        self.duration = duration
    }

    private enum CodingKeys: String, CodingKey {
        case id = "i"
        case title = "t"
        case artist = "a"
        case duration = "d"
    }
}

/// 一对有先后的歌:从 `from` 接到 `to`。
public struct SavedTransitionPair: Hashable, Sendable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

/// 一对歌的过渡,连同它是什么时候存的。
public struct SavedSongTransitionRecord: Codable, Hashable, Sendable {
    public var from: SavedTransitionSong
    public var to: SavedTransitionSong
    /// nil 表示删掉了。删除也要传到还留着它的设备,所以留一阵墓碑。
    public var transition: SavedSongTransition?
    public var updatedAt: Date

    public init(from: SavedTransitionSong, to: SavedTransitionSong, transition: SavedSongTransition?, updatedAt: Date) {
        self.from = from
        self.to = to
        self.transition = transition
        self.updatedAt = updatedAt
    }

    public var pair: SavedTransitionPair { SavedTransitionPair(from: from.id, to: to.id) }

    private enum CodingKeys: String, CodingKey {
        case from = "f"
        case to = "t"
        case transition = "x"
        case updatedAt = "u"
    }
}

/// 落盘和经键值存储同步的那一份:按一对歌一条。编码成一列记录、按 id 排好,
/// 两台设备编出来的字节一样,比较「云端那份变没变」时不会因为顺序不同误判。
public struct SavedSongTransitionState: Codable, Equatable, Sendable {
    public var records: [SavedTransitionPair: SavedSongTransitionRecord]

    public init(records: [SavedTransitionPair: SavedSongTransitionRecord] = [:]) {
        self.records = records
    }

    public static let empty = SavedSongTransitionState()

    private enum CodingKeys: String, CodingKey {
        case records = "r"
    }

    /// 单条读不出(比如被别的版本写坏)只丢那一条。
    private struct LossyRecord: Decodable {
        let record: SavedSongTransitionRecord?
        init(from decoder: Decoder) throws {
            record = try? SavedSongTransitionRecord(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let list = try container.decodeIfPresent([LossyRecord].self, forKey: .records) ?? []
        var records: [SavedTransitionPair: SavedSongTransitionRecord] = [:]
        for case let record? in list.map(\.record) {
            if let existing = records[record.pair], !SavedSongTransitionPolicy.wins(record, over: existing) { continue }
            records[record.pair] = record
        }
        self.records = records
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let ordered = records.values.sorted { lhs, rhs in
            lhs.from.id != rhs.from.id ? lhs.from.id < rhs.from.id : lhs.to.id < rhs.to.id
        }
        try container.encode(ordered, forKey: .records)
    }
}

// MARK: - 规则

public enum SavedSongTransitionPolicy {
    /// 最多存这么多对(含还没过期的删除记录),整份编码后一百多 KB 以内。存第 501 对时先丢最早的删除记录,
    /// 没有删除记录就丢最早存的那一对。
    public static let capacity = 500
    public static let shortestBlend: TimeInterval = 0.5
    public static let longestBlend: TimeInterval = 30
    /// 删除记录留这么久,好让删除传到别的设备。
    public static let tombstoneLifetime: TimeInterval = 120 * 24 * 60 * 60
    /// 键值存储所有键加起来只有 1 MB;这一份上传时超过预算就先裁最旧的,本机那份不裁。
    public static let uploadByteBudget = 112 * 1024
    /// 别的设备上同一个文件的长度差这么多以内算同一首。
    public static var durationMatchTolerance: TimeInterval { SongPlaybackRangeSyncPolicy.durationMatchTolerance }

    // MARK: 规整与用时夹住

    /// 存之前的规整:不是有限数的归零,不许负,长度落在最短与最长之间。和两首歌实际多长有关的部分
    /// 在用到的时候做(`applied`),那时才知道这台设备上的文件到底多长。
    public static func sanitized(_ transition: SavedSongTransition) -> SavedSongTransition {
        func nonNegative(_ value: TimeInterval) -> TimeInterval { value.isFinite ? max(0, value) : 0 }
        var result = transition
        result.blendStart = nonNegative(transition.blendStart)
        result.incomingStart = nonNegative(transition.incomingStart)
        let length = transition.blendLength.isFinite ? transition.blendLength : shortestBlend
        result.blendLength = min(max(length, shortestBlend), longestBlend)
        return result
    }

    /// 一首歌这次放得到的那一段(歌曲时间):播放时间段开着时是那一段,否则从 0 到整首的长度。
    public struct Span: Equatable, Sendable {
        public var start: TimeInterval
        public var end: TimeInterval

        public init(start: TimeInterval = 0, end: TimeInterval) {
            self.start = start
            self.end = end
        }

        public var length: TimeInterval { max(0, end - start) }

        var isUsable: Bool { start.isFinite && end.isFinite && start >= 0 && end > start }
    }

    /// 按两首歌这次实际放得到的长度夹好的过渡。
    public struct Applied: Equatable, Sendable {
        public var transition: SavedSongTransition
        /// 按实际长度改动过的几项(给日志看):`blend start`、`next song start`、`length`。
        public var clampedFields: [String]

        public init(transition: SavedSongTransition, clampedFields: [String] = []) {
            self.transition = transition
            self.clampedFields = clampedFields
        }

        /// 换成边界规则认的那份:A 在 `blendStart` 开始混,混 `blendLength`,在终点交给 B;B 从 `incomingStart` 放。
        public func boundaryTransition() -> TransitionBoundaryPolicy.SavedTransition {
            let saved = transition
            let plan = TransitionBoundaryPolicy.AdaptivePlan(
                triggerTime: saved.blendStart,
                overlap: saved.blendLength,
                playableEndpoint: saved.blendStart + saved.blendLength,
                curves: saved.curve.curves,
                minimumRamp: min(saved.blendLength, 0.5)
            )
            let seconds = SavedSongTransitionPolicy.seconds
            var reason = "saved \(seconds(saved.blendLength)) \(saved.curve.rawValue) blend at \(seconds(saved.blendStart)), "
                + "next song from \(seconds(saved.incomingStart))"
            if !clampedFields.isEmpty { reason += "; clamped \(clampedFields.joined(separator: ", "))" }
            return TransitionBoundaryPolicy.SavedTransition(plan: plan, reason: reason, incomingStart: saved.incomingStart)
        }
    }

    /// 用到时按两首歌这次放得到的那一段夹住:混合不长过任何一首,不早于 A 能放的开头、不晚于它的结尾,
    /// B 的起点之后至少还有一整段混合。哪一首长度不明,或者短到放不下最短的混合,就不用这份过渡(nil)。
    public static func applied(_ saved: SavedSongTransition, outgoing: Span, incoming: Span) -> Applied? {
        guard outgoing.isUsable, incoming.isUsable else { return nil }
        let wanted = sanitized(saved)
        let length = min(wanted.blendLength, outgoing.length, incoming.length)
        guard length >= shortestBlend else { return nil }
        var result = wanted
        result.blendLength = length
        result.blendStart = min(max(wanted.blendStart, outgoing.start), outgoing.end - length)
        result.incomingStart = min(max(wanted.incomingStart, incoming.start), incoming.end - length)
        var fields: [String] = []
        if !same(saved.blendStart, result.blendStart) { fields.append("blend start") }
        if !same(saved.incomingStart, result.incomingStart) { fields.append("next song start") }
        if !same(saved.blendLength, result.blendLength) { fields.append("length") }
        return Applied(transition: result, clampedFields: fields)
    }

    private static func same(_ lhs: TimeInterval, _ rhs: TimeInterval) -> Bool {
        lhs.isFinite && rhs.isFinite && abs(lhs - rhs) < 0.0005
    }

    static func seconds(_ value: TimeInterval) -> String {
        "\((value * 100).rounded() / 100)s"
    }

    // MARK: 认出同一对歌

    /// 一对歌的认法:两头各自的歌名加艺人。
    public static func matchKey(from: SavedTransitionSong, to: SavedTransitionSong) -> String {
        SongPlaybackRangeSyncPolicy.matchKey(title: from.title, artist: from.artist)
            + "\u{2}" + SongPlaybackRangeSyncPolicy.matchKey(title: to.title, artist: to.artist)
    }

    /// 两条记录说的是不是同一对歌:id 一样;或者认法一样,两头的长度都对得上
    /// (哪一边不知道长度时不拿长度否决)。
    public static func isSamePair(_ lhs: SavedSongTransitionRecord, _ rhs: SavedSongTransitionRecord) -> Bool {
        if lhs.pair == rhs.pair { return true }
        return durationsAgree(lhs.from.duration, rhs.from.duration)
            && durationsAgree(lhs.to.duration, rhs.to.duration)
            && matchKey(from: lhs.from, to: lhs.to) == matchKey(from: rhs.from, to: rhs.to)
    }

    static func durationsAgree(_ lhs: TimeInterval, _ rhs: TimeInterval) -> Bool {
        guard lhs > 0, rhs > 0, lhs.isFinite, rhs.isFinite else { return true }
        return abs(lhs - rhs) <= durationMatchTolerance
    }

    /// 决定这一对歌怎么过渡的那条记录:自己 id 的那条,或者别的设备上同一对歌的那条(`twinPairs` 是
    /// 认法相同的那些),谁后写谁算。可能是删除记录,调用方当作没有。
    public static func resolvedRecord(
        from: SavedTransitionSong,
        to: SavedTransitionSong,
        records: [SavedTransitionPair: SavedSongTransitionRecord],
        twinPairs: [SavedTransitionPair]
    ) -> SavedSongTransitionRecord? {
        let pair = SavedTransitionPair(from: from.id, to: to.id)
        var best = records[pair]
        for twinPair in twinPairs where twinPair != pair {
            guard let twin = records[twinPair],
                  durationsAgree(twin.from.duration, from.duration),
                  durationsAgree(twin.to.duration, to.duration) else { continue }
            if let current = best {
                if wins(twin, over: current) { best = twin }
            } else {
                best = twin
            }
        }
        return best
    }

    /// 设置里列出来的:同一对歌只列一条(几台设备各存了一份时看最新的那份),最新那份是删除就不列;
    /// 新存的在前。至多 `capacity` 条,不碰曲库。
    public static func listed(_ state: SavedSongTransitionState) -> [SavedSongTransitionRecord] {
        let newestFirst = state.records.values.sorted { lhs, rhs in
            lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : wins(lhs, over: rhs)
        }
        // 一个 id 对在字典里只有一条,所以按认法分组后组内比长度就够了。
        var seenByKey: [String: [SavedSongTransitionRecord]] = [:]
        var result: [SavedSongTransitionRecord] = []
        for record in newestFirst {
            let key = matchKey(from: record.from, to: record.to)
            if seenByKey[key, default: []].contains(where: { isSamePair($0, record) }) { continue }
            seenByKey[key, default: []].append(record)
            if record.transition != nil { result.append(record) }
        }
        return result
    }

    /// 和 `record` 说同一对歌的那些记录(包括它自己),删的时候一起记成删除,免得别的设备那份又冒出来。
    public static func samePairs(
        as record: SavedSongTransitionRecord,
        in state: SavedSongTransitionState
    ) -> [SavedTransitionPair] {
        state.records.values.filter { isSamePair($0, record) }.map(\.pair)
    }

    // MARK: 合并与上限

    /// 每一对歌后写者胜;同一时刻写的,存着的胜过删除,再比数值,哪台设备算都一样。
    public static func merge(_ lhs: SavedSongTransitionState, _ rhs: SavedSongTransitionState) -> SavedSongTransitionState {
        var merged = lhs.records
        for (pair, incoming) in rhs.records {
            guard let existing = merged[pair] else {
                merged[pair] = incoming
                continue
            }
            if wins(incoming, over: existing) { merged[pair] = incoming }
        }
        return SavedSongTransitionState(records: merged)
    }

    public static func wins(_ candidate: SavedSongTransitionRecord, over existing: SavedSongTransitionRecord) -> Bool {
        if candidate.updatedAt != existing.updatedAt { return candidate.updatedAt > existing.updatedAt }
        if (candidate.transition == nil) != (existing.transition == nil) { return candidate.transition != nil }
        guard let lhs = candidate.transition, let rhs = existing.transition else { return false }
        return (lhs.blendStart, lhs.incomingStart, lhs.blendLength, lhs.curve.rawValue)
            > (rhs.blendStart, rhs.incomingStart, rhs.blendLength, rhs.curve.rawValue)
    }

    /// 过期的删除记录不再留。
    public static func retained(_ state: SavedSongTransitionState, now: Date) -> SavedSongTransitionState {
        SavedSongTransitionState(records: state.records.filter { _, record in
            record.transition != nil || now.timeIntervalSince(record.updatedAt) < tombstoneLifetime
        })
    }

    /// 超过上限时先丢最早的删除记录,再丢最早存的过渡。
    public static func capped(
        _ state: SavedSongTransitionState,
        capacity: Int = SavedSongTransitionPolicy.capacity
    ) -> SavedSongTransitionState {
        let excess = state.records.count - max(0, capacity)
        guard excess > 0 else { return state }
        let dropOrder = state.records.values.sorted { lhs, rhs in
            let lhsLive = lhs.transition != nil
            let rhsLive = rhs.transition != nil
            if lhsLive != rhsLive { return !lhsLive }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.from.id != rhs.from.id ? lhs.from.id < rhs.from.id : lhs.to.id < rhs.to.id
        }
        var trimmed = state
        for record in dropOrder.prefix(excess) { trimmed.records.removeValue(forKey: record.pair) }
        return trimmed
    }

    /// 上传的那一份:放得下就全传,放不下先丢最旧的删除记录,再丢最旧的过渡。本机那份照旧全留。
    public static func uploadState(
        _ state: SavedSongTransitionState,
        byteBudget: Int = uploadByteBudget
    ) -> SavedSongTransitionState {
        guard let data = encode(state), data.count > byteBudget, !state.records.isEmpty else { return state }
        // 每条大约多少字节,量一次;按它估要丢几条,不必每丢一条重新编码。
        let perRecord = max(1, data.count / state.records.count)
        let dropCount = min(state.records.count, (data.count - byteBudget) / perRecord + 1)
        let trimmed = capped(state, capacity: state.records.count - dropCount)
        // 丢掉的那几条偏小时估少了,再来一轮。
        if let again = encode(trimmed), again.count > byteBudget, !trimmed.records.isEmpty {
            return uploadState(trimmed, byteBudget: byteBudget)
        }
        return trimmed
    }

    /// 上传的那一份能不能给云端添上它没有的。超出额度时两台设备丢掉的旧记录不完全一样,
    /// 只要不同就推的话,它们会一直互相覆盖。
    public static func brings(_ upload: SavedSongTransitionState, to remote: SavedSongTransitionState) -> Bool {
        merge(remote, upload) != remote
    }

    public static func encode(_ state: SavedSongTransitionState) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try? encoder.encode(state)
    }

    public static func decode(_ data: Data?) -> SavedSongTransitionState? {
        guard let data, !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(SavedSongTransitionState.self, from: data)
    }
}
