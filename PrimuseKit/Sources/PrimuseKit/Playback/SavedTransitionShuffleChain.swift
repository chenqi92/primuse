import Foundation

/// 存下的过渡里「哪首能接哪首」(#519 第三步:随机播放时从存好的过渡里挑着往下接)。
///
/// 认歌和播放时找同一对歌一样:id 一样;或者是别的设备存的,歌名加艺人一样、长度也对得上
/// (哪一边不知道长度时不拿长度否决)。只收还在的过渡,删掉的不算。存档至多 500 对,所以这份索引也很小。
public struct SavedTransitionLinks: Sendable {
    public static let empty = SavedTransitionLinks(records: [])

    private struct End: Sendable {
        let song: SavedTransitionSong
        let key: String
    }

    private struct Edge: Sendable {
        let from: End
        let to: End
    }

    private let edges: [Edge]
    private let outgoingByID: [String: [Int]]
    private let outgoingByKey: [String: [Int]]
    private let incomingByID: [String: [Int]]
    private let incomingByKey: [String: [Int]]

    /// - Parameter records: 存档里的记录;删除记录(`transition == nil`)跳过。
    public init(records: [SavedSongTransitionRecord]) {
        var edges: [Edge] = []
        var outgoingByID: [String: [Int]] = [:]
        var outgoingByKey: [String: [Int]] = [:]
        var incomingByID: [String: [Int]] = [:]
        var incomingByKey: [String: [Int]] = [:]
        for record in records where record.transition != nil && record.from.id != record.to.id {
            let edge = Edge(
                from: End(song: record.from, key: Self.key(of: record.from)),
                to: End(song: record.to, key: Self.key(of: record.to))
            )
            let index = edges.count
            edges.append(edge)
            outgoingByID[edge.from.song.id, default: []].append(index)
            outgoingByKey[edge.from.key, default: []].append(index)
            incomingByID[edge.to.song.id, default: []].append(index)
            incomingByKey[edge.to.key, default: []].append(index)
        }
        self.edges = edges
        self.outgoingByID = outgoingByID
        self.outgoingByKey = outgoingByKey
        self.incomingByID = incomingByID
        self.incomingByKey = incomingByKey
    }

    public var isEmpty: Bool { edges.isEmpty }

    /// 一首歌的认法:歌名加艺人。
    public static func key(of song: SavedTransitionSong) -> String {
        SongPlaybackRangeSyncPolicy.matchKey(title: song.title, artist: song.artist)
    }

    /// 存过从 `from` 接到 `to` 的过渡。
    public func links(_ from: SavedTransitionSong, to: SavedTransitionSong) -> Bool {
        let toKey = Self.key(of: to)
        return outgoing(from, key: Self.key(of: from)).contains { Self.refers($0.to, to: to, key: toKey) }
    }

    /// 从这首出发存过的过渡,记录里接到的那一头(歌和它的认法)。
    func successors(of song: SavedTransitionSong, key: String) -> [(song: SavedTransitionSong, key: String)] {
        outgoing(song, key: key).map { ($0.to.song, $0.to.key) }
    }

    /// 接到这首的过渡,记录里出发的那一头。
    func predecessors(of song: SavedTransitionSong, key: String) -> [(song: SavedTransitionSong, key: String)] {
        incoming(song, key: key).map { ($0.from.song, $0.from.key) }
    }

    /// 这首歌在哪条过渡里当过终点(只按 id 和认法粗筛,长度留给逐条比)。
    func mayBeTarget(id: String, key: String) -> Bool {
        incomingByID[id] != nil || incomingByKey[key] != nil
    }

    /// 这首歌在哪条过渡里当过起点。
    func mayBeSource(id: String, key: String) -> Bool {
        outgoingByID[id] != nil || outgoingByKey[key] != nil
    }

    private func outgoing(_ song: SavedTransitionSong, key: String) -> [Edge] {
        matching(outgoingByID[song.id], outgoingByKey[key]).filter { Self.refers($0.from, to: song, key: key) }
    }

    private func incoming(_ song: SavedTransitionSong, key: String) -> [Edge] {
        matching(incomingByID[song.id], incomingByKey[key]).filter { Self.refers($0.to, to: song, key: key) }
    }

    private func matching(_ byID: [Int]?, _ byKey: [Int]?) -> [Edge] {
        var seen = Set<Int>()
        return ((byID ?? []) + (byKey ?? [])).compactMap { seen.insert($0).inserted ? edges[$0] : nil }
    }

    private static func refers(_ end: End, to song: SavedTransitionSong, key: String) -> Bool {
        refers(end.song, endKey: end.key, to: song, key: key)
    }

    static func refers(_ recorded: SavedTransitionSong, endKey: String, to song: SavedTransitionSong, key: String) -> Bool {
        recorded.id == song.id
            || (endKey == key && SavedSongTransitionPolicy.durationsAgree(recorded.duration, song.duration))
    }
}

/// 随机播放时按存下的过渡往下接(#519 第三步)。
///
/// 在已经排好的随机顺序上再过一遍:刚放的那首存过接到某首的过渡、那首这一轮还没排到,就把它挪到后面接上,
/// 有好几首可接时随机挑一首;接不上时照原顺序取下一首,而这一首要是有存过接到它的歌还没排到,
/// 就把那首(以及再往前能接上的,至多 `maxPulledBack` 首)挪到它前面,这样存的那一处过渡也能听到。
/// 同一首歌在列表里出现几次就能用几次,每一项只排一次,所以存的过渡连成环也会走完。
/// 打头不动的那几项、随机时连着放的歌(#335)整块都不拆。
public enum SavedTransitionShuffleChain {
    /// 往前接时最多挪几首到这首前面。
    public static let maxPulledBack = 8

    /// - Parameters:
    ///   - order: 排好的随机顺序。
    ///   - preservingLeadingCount: 打头这几项不动(正在放的、手动插队的、已经给人看过的「接下来」)。
    ///     截口落在连着放的一块中间时,这块剩下的也不动。
    ///   - previous: 打头不动的一项也没有时,排在这串前面的那首(上一轮最后放的),从它接起。
    ///   - song: 这一项是哪首歌(整首);nil 的不参与接。
    ///   - linked: 随机时前一项和后一项连着放(#335),整块一起挪。
    public static func chained<Element, Generator: RandomNumberGenerator>(
        _ order: [Element],
        preservingLeadingCount: Int = 0,
        after previous: SavedTransitionSong? = nil,
        links: SavedTransitionLinks,
        song: (Element) -> SavedTransitionSong?,
        linked: (Element, Element) -> Bool = { _, _ in false },
        using generator: inout Generator
    ) -> [Element] {
        guard !links.isEmpty, order.count > 1 else { return order }
        var fixedCount = min(max(preservingLeadingCount, 0), order.count)
        while fixedCount > 0, fixedCount < order.count, linked(order[fixedCount - 1], order[fixedCount]) {
            fixedCount += 1
        }
        var units: [Range<Int>] = []
        var start = fixedCount
        for index in fixedCount..<order.count where index > start && !linked(order[index - 1], order[index]) {
            units.append(start..<index)
            start = index
        }
        if start < order.count { units.append(start..<order.count) }
        guard units.count > 1 else { return order }

        var pool = Pool(links: links)
        for (unit, range) in units.enumerated() {
            pool.add(unit: unit, head: song(order[range.lowerBound]), tail: song(order[range.upperBound - 1]))
        }
        guard pool.hasLinks else { return order }

        var result = Array(order[0..<fixedCount])
        result.reserveCapacity(order.count)
        var last: Pool.Info?
        if fixedCount > 0 {
            last = song(order[fixedCount - 1]).map(Pool.Info.init)
        } else {
            last = previous.map(Pool.Info.init)
        }
        var used = [Bool](repeating: false, count: units.count)
        var remaining = units.count
        var cursor = 0

        func emit(_ unit: Int) {
            used[unit] = true
            remaining -= 1
            result.append(contentsOf: order[units[unit]])
            last = pool.tails[unit]
        }

        while remaining > 0 {
            if let tail = last {
                let next = pool.units(following: tail).filter { !used[$0] }
                if let pick = next.randomElement(using: &generator) {
                    emit(pick)
                    continue
                }
            }
            while used[cursor] { cursor += 1 }
            var run = [cursor]
            while run.count <= maxPulledBack {
                let before = pool.units(leadingInto: run[0]).filter { !used[$0] && !run.contains($0) }
                guard let pick = before.randomElement(using: &generator) else { break }
                run.insert(pick, at: 0)
            }
            for unit in run { emit(unit) }
        }
        return result
    }

    /// 还没排的那些块,按块头 / 块尾认歌,只收存档里出现过的歌。
    private struct Pool {
        struct Info {
            let song: SavedTransitionSong
            let key: String

            init(_ song: SavedTransitionSong) {
                self.song = song
                key = SavedTransitionLinks.key(of: song)
            }
        }

        let links: SavedTransitionLinks
        var heads: [Int: Info] = [:]
        var tails: [Int: Info] = [:]
        private var headsByID: [String: [Int]] = [:]
        private var headsByKey: [String: [Int]] = [:]
        private var tailsByID: [String: [Int]] = [:]
        private var tailsByKey: [String: [Int]] = [:]

        init(links: SavedTransitionLinks) {
            self.links = links
        }

        var hasLinks: Bool { !headsByID.isEmpty || !tailsByID.isEmpty }

        mutating func add(unit: Int, head: SavedTransitionSong?, tail: SavedTransitionSong?) {
            if let head {
                let info = Info(head)
                heads[unit] = info
                if links.mayBeTarget(id: head.id, key: info.key) {
                    headsByID[head.id, default: []].append(unit)
                    headsByKey[info.key, default: []].append(unit)
                }
            }
            if let tail {
                let info = Info(tail)
                tails[unit] = info
                if links.mayBeSource(id: tail.id, key: info.key) {
                    tailsByID[tail.id, default: []].append(unit)
                    tailsByKey[info.key, default: []].append(unit)
                }
            }
        }

        /// 块头能接在 `tail` 后面的那些块,按原先后排。
        func units(following tail: Info) -> [Int] {
            var found = Set<Int>()
            for target in links.successors(of: tail.song, key: tail.key) {
                for unit in (headsByID[target.song.id] ?? []) + (headsByKey[target.key] ?? []) {
                    guard let head = heads[unit],
                          SavedTransitionLinks.refers(target.song, endKey: target.key, to: head.song, key: head.key)
                    else { continue }
                    found.insert(unit)
                }
            }
            return found.sorted()
        }

        /// 块尾能接进 `unit` 块头的那些块,按原先后排。
        func units(leadingInto unit: Int) -> [Int] {
            guard let head = heads[unit] else { return [] }
            var found = Set<Int>()
            for source in links.predecessors(of: head.song, key: head.key) {
                for candidate in (tailsByID[source.song.id] ?? []) + (tailsByKey[source.key] ?? []) {
                    guard candidate != unit, let tail = tails[candidate],
                          SavedTransitionLinks.refers(source.song, endKey: source.key, to: tail.song, key: tail.key)
                    else { continue }
                    found.insert(candidate)
                }
            }
            return found.sorted()
        }
    }
}
