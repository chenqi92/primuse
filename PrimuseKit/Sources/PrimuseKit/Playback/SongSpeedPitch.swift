import Foundation

// MARK: - 数值

/// 音乐的速度与升降调合起来的一份。设置里的通用值是一份,打开了「只用于这首歌」的歌各自带一份(REQ-495)。
///
/// 两种控制方式(`PlaybackSpeedPitchMode`)各记各的数,换过去再换回来还是原来的;存进来的数都落在能用的范围里。
/// 改法和设置里的通用值(`PlaybackSettingsStore`)一样,播放页上同一组控件改哪一份都是同一个结果。
public struct MusicSpeedPitch: Hashable, Sendable {
    public private(set) var mode: PlaybackSpeedPitchMode
    /// 独立控制时的速度,音调不变。
    public private(set) var independentRate: Float
    /// 独立控制时的升降调(半音)。
    public private(set) var pitchSemitones: Int
    /// 变速变调联动时的倍率,音高跟着它走。
    public private(set) var varispeedRate: Float

    public init(
        mode: PlaybackSpeedPitchMode = .independent,
        independentRate: Float = VarispeedPolicy.defaultRate,
        pitchSemitones: Int = 0,
        varispeedRate: Float = VarispeedPolicy.defaultRate
    ) {
        self.mode = mode
        self.independentRate = VarispeedPolicy.clampedRate(independentRate)
        self.pitchSemitones = PlaybackPitchPolicy.clamped(pitchSemitones)
        self.varispeedRate = VarispeedPolicy.clampedRate(varispeedRate)
    }

    /// 歌走多快。
    public var rate: Float { mode == .varispeed ? varispeedRate : independentRate }

    /// 改当前这种控制方式的速度。
    public mutating func setRate(_ rate: Float) {
        let clamped = VarispeedPolicy.clampedRate(rate)
        if mode == .varispeed {
            varispeedRate = clamped
        } else {
            independentRate = clamped
        }
    }

    public mutating func setMode(_ mode: PlaybackSpeedPitchMode) {
        self.mode = mode
    }

    /// 按变速变调联动改;原来是独立控制的就换过去,独立控制那边的速度留着。
    public mutating func setVarispeedRate(_ rate: Float) {
        mode = .varispeed
        varispeedRate = VarispeedPolicy.clampedRate(rate)
    }

    public mutating func setPitchSemitones(_ semitones: Int) {
        pitchSemitones = PlaybackPitchPolicy.clamped(semitones)
    }

    /// 当前这种控制方式回到原速原调,另一种的数不动。
    public mutating func resetActiveMode() {
        switch mode {
        case .independent:
            independentRate = VarispeedPolicy.defaultRate
            pitchSemitones = 0
        case .varispeed:
            varispeedRate = VarispeedPolicy.defaultRate
        }
    }
}

extension MusicSpeedPitch: Codable {
    private enum CodingKeys: String, CodingKey {
        case mode = "m"
        case independentRate = "r"
        case pitchSemitones = "p"
        case varispeedRate = "v"
    }

    /// 别的版本写进来的数照样夹一遍;这里还不认识的控制方式按独立控制读,不让整条记录读不出来。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: (try? container.decodeIfPresent(PlaybackSpeedPitchMode.self, forKey: .mode)) ?? .independent,
            independentRate: try container.decodeIfPresent(Float.self, forKey: .independentRate) ?? VarispeedPolicy.defaultRate,
            pitchSemitones: try container.decodeIfPresent(Int.self, forKey: .pitchSemitones) ?? 0,
            varispeedRate: try container.decodeIfPresent(Float.self, forKey: .varispeedRate) ?? VarispeedPolicy.defaultRate
        )
    }

    /// 和默认一样的项不写:整份要放进键值存储,能短则短。读的时候缺的项就是默认值。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if mode != .independent { try container.encode(mode, forKey: .mode) }
        if independentRate != VarispeedPolicy.defaultRate { try container.encode(independentRate, forKey: .independentRate) }
        if pitchSemitones != 0 { try container.encode(pitchSemitones, forKey: .pitchSemitones) }
        if varispeedRate != VarispeedPolicy.defaultRate { try container.encode(varispeedRate, forKey: .varispeedRate) }
    }
}

/// 一首歌放出来实际是什么速度、什么调:已经算进输出方式、有声内容、卡拉OK 练习这些限制。
public struct AppliedMusicSpeedPitch: Sendable {
    public let rate: Float
    public let pitchSemitones: Int
    /// 音高跟着速度走(变速变调联动);这时没有单独的升降调。
    public let linksPitchToSpeed: Bool

    public init(rate: Float, pitchSemitones: Int, linksPitchToSpeed: Bool) {
        self.rate = rate
        self.pitchSemitones = linksPitchToSpeed ? 0 : pitchSemitones
        self.linksPitchToSpeed = linksPitchToSpeed
    }

    /// 两首听起来是不是同一个速度、同一个调。变速变调的单元接在两首歌后面、只有一个,
    /// 只有一样时才能连着放或叠着放;不一样就得等前一首放完再换。
    /// 都是原速时,用哪种控制方式没有区别。
    public func soundsLike(_ other: AppliedMusicSpeedPitch) -> Bool {
        guard abs(rate - other.rate) < VarispeedPolicy.unityTolerance,
              pitchSemitones == other.pitchSemitones else { return false }
        return !VarispeedPolicy.isActiveRate(rate) || linksPitchToSpeed == other.linksPitchToSpeed
    }
}

// MARK: - 开关

/// 「只用于这首歌」打开、关上时,这首歌和通用值各该是多少。
///
/// 常见的做法是先在播放页把速度调好、再想到打开开关,这时通用值已经跟着改了:只把这首记下来的话,下一首还是快的,
/// 照样得自己调回去。所以记着这首歌放着时在播放页调之前的通用值,打开时放回去 —— 现在的数归这首,别的歌还是
/// 原来的样子。在设置里改的、别的设备同步来的,是给所有歌的,不往回退。
public struct SongSpeedPitchSwitch: Equatable, Sendable {
    private struct Adjustment: Equatable, Sendable {
        var before: MusicSpeedPitch
        var after: MusicSpeedPitch
    }

    private struct SwitchedOff: Equatable, Sendable {
        var own: MusicSpeedPitch
        var general: MusicSpeedPitch
    }

    private var adjustment: Adjustment?
    private var switchedOff: SwitchedOff?

    public init() {}

    /// 换到了另一首歌。
    public mutating func songBegan() {
        adjustment = nil
        switchedOff = nil
    }

    /// 放着这首歌时,在播放页上把通用值从 `before` 调成了 `after`。连着调几下算一次,退回第一下之前。
    public mutating func generalAdjusted(from before: MusicSpeedPitch, to after: MusicSpeedPitch) {
        if let adjustment, adjustment.after == before {
            self.adjustment = Adjustment(before: adjustment.before, after: after)
        } else {
            adjustment = Adjustment(before: before, after: after)
        }
    }

    /// 打开:返回这首歌自己的值,和通用值该改成多少。
    ///
    /// 刚关上又打开(来回听听差别)、中间没动过数的,拿回关上之前的那份。
    public mutating func turnOn(general: MusicSpeedPitch) -> (own: MusicSpeedPitch, general: MusicSpeedPitch) {
        defer {
            adjustment = nil
            switchedOff = nil
        }
        if let switchedOff, switchedOff.general == general { return (switchedOff.own, general) }
        guard let adjustment, adjustment.after == general else { return (general, general) }
        return (general, adjustment.before)
    }

    /// 关上:这首歌回到通用值。
    public mutating func turnOff(own: MusicSpeedPitch, general: MusicSpeedPitch) {
        adjustment = nil
        switchedOff = SwitchedOff(own: own, general: general)
    }
}

// MARK: - 同步

/// 一首歌自己的速度与升降调,连同是什么时候设的。`value` 为 nil 表示关掉了:关掉也要传到还留着它的设备。
public struct SongSpeedPitchRecord: Codable, Hashable, Sendable {
    public var value: MusicSpeedPitch?
    public var updatedAt: Date
    /// 这是哪首歌:别的设备上、重新加过音乐源以后,同一个文件的 `Song.id` 不一样,靠这几项认出来。
    public var title: String
    public var artist: String
    public var songDuration: TimeInterval

    public init(value: MusicSpeedPitch?, updatedAt: Date, title: String, artist: String, songDuration: TimeInterval) {
        self.value = value
        // 按落盘用的精度记,写出去再读回来还是同一个时刻,不会被当成又改了一次。
        self.updatedAt = Date(timeIntervalSince1970: updatedAt.timeIntervalSince1970)
        self.title = title
        self.artist = artist
        self.songDuration = songDuration
    }

    private enum CodingKeys: String, CodingKey {
        case value = "s"
        case updatedAt = "u"
        case title = "t"
        case artist = "a"
        case songDuration = "d"
    }
}

/// 落盘和经键值存储同步的那一份:按歌曲 id 一条,歌单和专辑另放一格(`SpeedPitchCollection.key`)。
/// 放在同一份里是因为键值存储的总额度已经分完;旧版本不认识这一格,它推上去时会漏掉,认识的设备再补回来。
public struct SongSpeedPitchSyncState: Codable, Equatable, Sendable {
    public var records: [String: SongSpeedPitchRecord]
    public var collections: [String: SongSpeedPitchRecord]

    public init(records: [String: SongSpeedPitchRecord] = [:], collections: [String: SongSpeedPitchRecord] = [:]) {
        self.records = records
        self.collections = collections
    }

    public static let empty = SongSpeedPitchSyncState()

    private enum CodingKeys: String, CodingKey {
        case records = "r"
        case collections = "c"
    }

    /// 单条读不出(比如被别的版本写坏)只丢那一条。
    private struct LossyRecord: Decodable {
        let record: SongSpeedPitchRecord?
        init(from decoder: Decoder) throws {
            record = try? SongSpeedPitchRecord(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossy = try container.decodeIfPresent([String: LossyRecord].self, forKey: .records) ?? [:]
        records = lossy.compactMapValues(\.record)
        let lossyCollections = try? container.decodeIfPresent([String: LossyRecord].self, forKey: .collections)
        collections = (lossyCollections ?? [:]).compactMapValues(\.record)
    }

    /// 没设过歌单、专辑时写出来的和以前一模一样。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(records, forKey: .records)
        if !collections.isEmpty { try container.encode(collections, forKey: .collections) }
    }
}

/// 单独设过速度与升降调的歌怎么存、怎么在设备之间合并,做法和播放时间段的同步一样(`SongPlaybackRangeSyncPolicy`):
/// 一首歌一条,后写者胜,关掉的留一阵墓碑。
public enum SongSpeedPitchSyncPolicy {
    /// 最多记这么多首(含还没过期的关掉记录)。再多时先丢最早关掉的,再丢最早设的。
    public static let capacity = 500
    /// 关掉的记录留这么久,好让它传到别的设备。
    public static let tombstoneLifetime: TimeInterval = 120 * 24 * 60 * 60
    /// 键值存储所有键加起来只有 1 MB;这一份上传时超过预算先裁最旧的,本机那份不裁。
    public static let uploadByteBudget = 80 * 1024

    /// 一首歌的认法,和播放时间段的一样:歌名加艺人。
    public static func matchKey(title: String, artist: String?) -> String {
        SongPlaybackRangeSyncPolicy.matchKey(title: title, artist: artist)
    }

    /// 这首歌的记录在哪几个 id 下:自己的 id,加上 `twinIDs`(认法相同的那些)里长度对得上的。
    /// 哪一边的长度还不知道(0)就不去认别的 id,只看自己的:没读过标签的歌,歌名就是文件名、也没有艺人,
    /// 各个文件夹里的「01」都叫一个名字,那样认会把别的歌的速度拿来用,关掉时还会连别的歌的一起关掉。
    public static func sameSongIDs(
        songID: String,
        songDuration: TimeInterval,
        records: [String: SongSpeedPitchRecord],
        twinIDs: [String]
    ) -> [String] {
        var ids = records[songID] == nil ? [] : [songID]
        for twinID in twinIDs where twinID != songID {
            guard let twin = records[twinID], lengthsAgree(twin.songDuration, songDuration) else { continue }
            ids.append(twinID)
        }
        return ids
    }

    /// 决定这首歌用哪条记录:同一首歌在几个 id 下的那几条里谁后写谁算。可能是关掉的记录。
    public static func resolvedRecord(
        songID: String,
        songDuration: TimeInterval,
        records: [String: SongSpeedPitchRecord],
        twinIDs: [String]
    ) -> SongSpeedPitchRecord? {
        var best: SongSpeedPitchRecord?
        for id in sameSongIDs(songID: songID, songDuration: songDuration, records: records, twinIDs: twinIDs) {
            guard let record = records[id] else { continue }
            if let current = best, !wins(record, over: current) { continue }
            best = record
        }
        return best
    }

    /// 一次改动记下的时刻:一定比它要盖掉的那条晚。别的设备时钟走快了,这边改的也不会输给旧的那份。
    public static func changeDate(now: Date, replacing previous: SongSpeedPitchRecord?) -> Date {
        guard let previous, now.timeIntervalSince(previous.updatedAt) < 0.001 else { return now }
        return previous.updatedAt.addingTimeInterval(0.001)
    }

    /// 打开开关时标签还没读到的那条(歌名是文件名、没有艺人,长度可能也不知道),知道以后补全;没有可补的为 nil。
    /// 不补的话别的设备上、重新加过音乐源以后认不出它。只补缺的,知道得少的盖不掉知道得多的;值没有变,
    /// 时刻只往后挪一毫秒,也盖不过别的设备后来改的。
    public static func completed(
        _ record: SongSpeedPitchRecord,
        title: String,
        artist: String,
        songDuration: TimeInterval
    ) -> SongSpeedPitchRecord? {
        let learnsTags = record.artist.isEmpty && !artist.isEmpty
        let learnsLength = record.songDuration <= 0 && songDuration > 0 && songDuration.isFinite
        guard learnsTags || learnsLength else { return nil }
        return SongSpeedPitchRecord(
            value: record.value,
            updatedAt: changeDate(now: record.updatedAt, replacing: record),
            title: learnsTags ? title : record.title,
            artist: learnsTags ? artist : record.artist,
            songDuration: learnsLength ? songDuration : record.songDuration
        )
    }

    /// 把这几个 id 下还开着的都记成关掉。同一首歌的几份要一起关:只关最新的那份,等它的墓碑过期、
    /// 或者先被上限挤掉,旧的那份会再冒出来。
    public static func turnedOff(_ ids: [String], in state: SongSpeedPitchSyncState, now: Date) -> SongSpeedPitchSyncState {
        var result = state
        for id in ids {
            guard let record = state.records[id], record.value != nil else { continue }
            result.records[id] = SongSpeedPitchRecord(
                value: nil,
                updatedAt: changeDate(now: now, replacing: record),
                title: record.title,
                artist: record.artist,
                songDuration: record.songDuration
            )
        }
        return result
    }

    /// 两边的长度都知道、差不多一样。
    static func lengthsAgree(_ lhs: TimeInterval, _ rhs: TimeInterval) -> Bool {
        guard lhs > 0, rhs > 0, lhs.isFinite, rhs.isFinite else { return false }
        return abs(lhs - rhs) <= SongPlaybackRangeSyncPolicy.durationMatchTolerance
    }

    /// 设置里列出来的一首。
    public struct Listing: Identifiable, Equatable, Sendable {
        public let id: String
        public let record: SongSpeedPitchRecord

        public init(id: String, record: SongSpeedPitchRecord) {
            self.id = id
            self.record = record
        }
    }

    /// 设置里的列表:同一首歌只列一条(几个 id 各有一份时看最新的),最新那份是关掉的就不列;新设的在前。
    public static func listed(_ state: SongSpeedPitchSyncState) -> [Listing] {
        let newestFirst = state.records.map { Listing(id: $0.key, record: $0.value) }.sorted { lhs, rhs in
            if wins(lhs.record, over: rhs.record) { return true }
            if wins(rhs.record, over: lhs.record) { return false }
            return lhs.id < rhs.id
        }
        var seen: [String: [SongSpeedPitchRecord]] = [:]
        var result: [Listing] = []
        for listing in newestFirst {
            let record = listing.record
            let key = matchKey(title: record.title, artist: record.artist)
            if seen[key, default: []].contains(where: { lengthsAgree($0.songDuration, record.songDuration) }) { continue }
            seen[key, default: []].append(record)
            if record.value != nil { result.append(listing) }
        }
        return result
    }

    /// 每首歌后写者胜;同一时刻写的,开着的胜过关掉的,再比数值,哪台设备算都一样。
    public static func merge(_ lhs: SongSpeedPitchSyncState, _ rhs: SongSpeedPitchSyncState) -> SongSpeedPitchSyncState {
        let later: (SongSpeedPitchRecord, SongSpeedPitchRecord) -> SongSpeedPitchRecord = { existing, incoming in
            wins(incoming, over: existing) ? incoming : existing
        }
        return SongSpeedPitchSyncState(
            records: lhs.records.merging(rhs.records, uniquingKeysWith: later),
            collections: lhs.collections.merging(rhs.collections, uniquingKeysWith: later)
        )
    }

    public static func wins(_ candidate: SongSpeedPitchRecord, over existing: SongSpeedPitchRecord) -> Bool {
        let lhsTime = candidate.updatedAt.timeIntervalSinceReferenceDate
        let rhsTime = existing.updatedAt.timeIntervalSinceReferenceDate
        if lhsTime != rhsTime { return lhsTime > rhsTime }
        guard let lhs = candidate.value else { return false }
        guard let rhs = existing.value else { return true }
        let lhsNumbers = (lhs.mode.rawValue, lhs.independentRate, lhs.pitchSemitones, lhs.varispeedRate)
        let rhsNumbers = (rhs.mode.rawValue, rhs.independentRate, rhs.pitchSemitones, rhs.varispeedRate)
        if lhsNumbers != rhsNumbers { return lhsNumbers > rhsNumbers }
        // 两台设备各自补全了同一条(`completed`):也要定出同一份,不然会你推一次我推一次。
        return (candidate.songDuration, candidate.title, candidate.artist)
            > (existing.songDuration, existing.title, existing.artist)
    }

    /// 过期的关掉记录不再留。
    public static func retained(_ state: SongSpeedPitchSyncState, now: Date) -> SongSpeedPitchSyncState {
        let isKept: (String, SongSpeedPitchRecord) -> Bool = { _, record in
            record.value != nil || now.timeIntervalSince(record.updatedAt) < tombstoneLifetime
        }
        return SongSpeedPitchSyncState(
            records: state.records.filter(isKept), collections: state.collections.filter(isKept)
        )
    }

    /// 超过上限时先丢最早关掉的,再丢最早设的。
    public static func capped(
        _ state: SongSpeedPitchSyncState,
        capacity: Int = SongSpeedPitchSyncPolicy.capacity
    ) -> SongSpeedPitchSyncState {
        SongSpeedPitchSyncState(
            records: capped(state.records, to: capacity), collections: capped(state.collections, to: collectionCapacity)
        )
    }

    private static func capped(_ records: [String: SongSpeedPitchRecord], to capacity: Int) -> [String: SongSpeedPitchRecord] {
        let excess = records.count - max(0, capacity)
        guard excess > 0 else { return records }
        let dropOrder = records.sorted { lhs, rhs in
            if (lhs.value.value == nil) != (rhs.value.value == nil) { return lhs.value.value == nil }
            let lhsTime = lhs.value.updatedAt.timeIntervalSinceReferenceDate
            let rhsTime = rhs.value.updatedAt.timeIntervalSinceReferenceDate
            return lhsTime != rhsTime ? lhsTime < rhsTime : lhs.key < rhs.key
        }
        var trimmed = records
        for (id, _) in dropOrder.prefix(excess) { trimmed.removeValue(forKey: id) }
        return trimmed
    }

    /// 上传的那一份:放得下就全传,放不下先丢最旧的关掉记录,再丢最早设的。本机那份照旧全留。
    /// 丢的都是单曲那一格:歌单、专辑的上限(`collectionCapacity`)本来就只占额度的一小块。
    public static func uploadState(
        _ state: SongSpeedPitchSyncState,
        byteBudget: Int = uploadByteBudget
    ) -> SongSpeedPitchSyncState {
        guard let data = encode(state), data.count > byteBudget, !state.records.isEmpty else { return state }
        // 每条大约多少字节,量一次;按它估要丢几条,不必每丢一条重新编码。
        let perRecord = max(1, data.count / state.records.count)
        let dropCount = min(state.records.count, (data.count - byteBudget) / perRecord + 1)
        // 丢掉的那几条偏小时估少了,就再来一轮。
        return uploadState(capped(state, capacity: state.records.count - dropCount), byteBudget: byteBudget)
    }

    /// 上传的那一份能不能给云端添上它没有的。超出额度时两台设备丢掉的旧记录不完全一样,
    /// 只要不同就推的话,它们会一直互相覆盖。
    public static func brings(_ upload: SongSpeedPitchSyncState, to remote: SongSpeedPitchSyncState) -> Bool {
        merge(remote, upload) != remote
    }

    public static func encode(_ state: SongSpeedPitchSyncState) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return try? encoder.encode(state)
    }

    public static func decode(_ data: Data?) -> SongSpeedPitchSyncState? {
        guard let data, !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(SongSpeedPitchSyncState.self, from: data)
    }
}
