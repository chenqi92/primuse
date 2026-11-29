import Foundation

/// 一轮扫描累积的歌曲表(原来是 `var allSongs = existingSongs` 加一份 `[id: 下标]`)。
///
/// 开头那份已有的歌原样共用,不复制:改过的行按下标记在旁边,新歌另起一段,只在交出终态快照
/// (`songs`)或删去这轮没见到的行(`removeAll(where:)`)时才拼成一整份。原来第一次改一行就会
/// 写时复制出整个源的歌曲数组,扫描期间一直两份并存。
///
/// 下标、计数、遍历顺序、按 id 找下标(同一 id 出现多次时指向最后一次)与原来的 `[Song]` 加字典完全一致;
/// 终态快照的内容与顺序也一样。删过之后不再按 id 找下标(原来那份字典此时已经过期,之后也没人用)。
///
/// 歌曲模型不在内存里时(S7f,`init(catalog:)`)开头那份是目录作答的「开始时已有的歌」:前面那段下标对应它的位置,
/// 取一行时问 `ScanExistingSongs`(走查改过的先),改那一段不另记(这时走查不交终态快照,改过的行已经记在走查里)。
public struct ScanSongAccumulator: Sendable {
    // crash-pattern: allow library-array-property 一轮扫描里的局部值,与调用方传进来的已有歌曲共用同一份数组,扫描结束即放掉
    private var base: [Song]
    private var replacements: [Int: Song] = [:]
    // crash-pattern: allow library-array-property 只有这一轮新发现的歌,以这一轮扫描为界
    private var appended: [Song] = []
    private var indexByID: [String: Int]
    /// 目录作答时开头那一段(位置与 `ScanStartIndex` 相同);nil 时开头那一段是 `base`。
    private let startLookup: ScanExistingSongs?

    public init(_ songs: [Song]) {
        base = songs
        var index: [String: Int] = [:]
        index.reserveCapacity(songs.count)
        for (offset, song) in songs.enumerated() { index[song.id] = offset }
        indexByID = index
        startLookup = nil
    }

    /// 目录作答:开头那一段是 `existing.catalog` 的开始索引(不复制、不取整首歌)。
    public init(catalog existing: ScanExistingSongs) {
        base = []
        indexByID = [:]
        startLookup = existing.catalog == nil ? nil : existing
    }

    private var startCount: Int { startLookup?.catalog?.start.count ?? base.count }
    public var count: Int { startCount + appended.count }
    public var isEmpty: Bool { count == 0 }
    public var indices: Range<Int> { 0..<count }

    public subscript(position: Int) -> Song {
        get {
            if let startLookup, let start = startLookup.catalog?.start, position < start.count {
                let id = start.ids[position]
                // 开始时有、取不出来的(别处删掉了):给一行只有 id 的占位,走查拿它比较时总是「不同」。
                return startLookup[id] ?? Song(id: id, title: "", fileFormat: .mp3, filePath: start.paths[position], sourceID: start.sourceID)
            }
            if position < base.count { return replacements[position] ?? base[position] }
            return appended[position - startCount]
        }
        set {
            if startLookup != nil, position < startCount { return }
            if position < base.count {
                replacements[position] = newValue
            } else {
                appended[position - startCount] = newValue
            }
        }
    }

    /// 这个 id 最后一次出现的下标。
    public func index(ofID id: String) -> Int? {
        if let start = startLookup?.catalog?.start {
            return indexByID[id] ?? start.position(of: id)
        }
        return indexByID[id]
    }

    /// 这个下标上那一首的 id(不取整首歌)。
    public func id(at position: Int) -> String {
        if let start = startLookup?.catalog?.start, position < start.count { return start.ids[position] }
        return self[position].id
    }

    /// 表里 id 在 `ids` 中的有几行(按下标数,同一 id 出现几次算几次)。只看 id,目录作答时也不取整首歌。
    public func countIDs(in ids: Set<String>) -> Int {
        var kept = 0
        for position in indices where ids.contains(id(at: position)) { kept += 1 }
        return kept
    }

    public mutating func append(_ song: Song) {
        appended.append(song)
        indexByID[song.id] = count - 1
    }

    /// 删掉满足条件的行,其余保持先后。之后按 id 找下标一律返回 nil。目录作答时不用(那时走查不交终态快照)。
    public mutating func removeAll(where shouldBeRemoved: (Song) throws -> Bool) rethrows {
        assert(startLookup == nil, "a catalog-backed walk carries no terminal snapshot")
        var kept: [Song] = []
        kept.reserveCapacity(count)
        for position in indices {
            let song = self[position]
            if try !shouldBeRemoved(song) { kept.append(song) }
        }
        base = kept
        replacements = [:]
        appended = []
        indexByID = [:]
    }

    /// 整份歌曲表(终态快照)。一行没改、没有新歌时就是开头那份本身,不复制。
    public var songs: [Song] {
        assert(startLookup == nil, "a catalog-backed walk carries no terminal snapshot")
        guard !replacements.isEmpty || !appended.isEmpty else { return base }
        var result = base
        for (position, song) in replacements { result[position] = song }
        result.append(contentsOf: appended)
        return result
    }

    /// 改过的行数加新歌数(测试与诊断)。
    public var overlayCount: Int { replacements.count + appended.count }
}
