import Foundation

/// 按路径认文件的源,在扫描索引里给文件用的键。
public enum SourceSyncPathKey {
    public static func plain(_ path: String) -> String { "path:\(path.lowercased())" }

    /// 同一个文件夹里有只差大小写或 Unicode 写法的文件时用:平常的键会把它们记成一条
    /// (`String` 相等也不分 Unicode 写法),后面接上路径本来的字节,各占一条。
    public static func distinct(_ path: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(path.utf8.count * 2)
        for byte in path.utf8 {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 15)])
        }
        return plain(path) + "//" + String(decoding: bytes, as: UTF8.self)
    }
}

/// 一轮文件走查开始时「这个源已有的歌」的紧凑索引(S7f):每首只留 id、路径与几样标记(CUE 分轨、光盘镜像分轨、
/// 是不是曲库里的行),不留整首歌。歌曲模型不在内存里时由曲库目录的一个版本建(`forEachScanStartEntry`),代替模型在
/// 内存里时交给走查的那份歌曲数组;顺序与那份数组相同:续扫带回来的行在前,接着是曲库里这个源的歌(库内顺序,同 id 的
/// 不再加),最后是本机删掉的文件分段。
///
/// 回答的问题与 `IndexedSongSnapshot` 对「原」字头的那几个相同:按 id 认不认得(同 id 先到的为准)、按 id 取原路径、
/// 按原路径认 id(只认这个源、不是 CUE 分轨的行,同一路径上有两首就谁都不认)。整首歌由 `ScanExistingSongsFromCatalog`
/// 按目录、按 id 现取。
public struct ScanStartIndex: Sendable {
    // crash-pattern: allow song-id-collection-property 一轮走查里的局部值,以这一个源为界(每首一个与目录共用存储的字符串),走查结束即放掉
    public private(set) var ids: [String] = []
    public private(set) var paths: [String] = []
    private var flags: [UInt8] = []
    private var positionByID: [String: Int32] = [:]
    private var positionByOriginalPath: [String: Int32] = [:]
    /// 同一路径上不止一首时的各首。`String` 相等不分 Unicode 写法,两个只差写法的文件也落在这里,很少。
    private var positionsBySharedPath: [String: [Int32]] = [:]
    public let sourceID: String
    public let matchesOriginalPaths: Bool
    /// 曲库里的行有几首(不含续扫带回来、曲库里没有的行与本机删掉的分段)。
    public private(set) var libraryRowCount = 0

    private static let cueTrack: UInt8 = 1
    private static let discImageTrack: UInt8 = 2
    private static let libraryRow: UInt8 = 4

    public init(sourceID: String, matchesOriginalPaths: Bool) {
        self.sourceID = sourceID
        self.matchesOriginalPaths = matchesOriginalPaths
    }

    public var count: Int { ids.count }
    public var isEmpty: Bool { ids.isEmpty }

    /// 加一首。这个 id 已经在了就不再加(同交给走查的数组按 id 去重),是曲库里的行时给已有的那一首补上记号。
    /// `ofThisSource` 为 false 的行(续扫带回来的行理应都是这个源的)不按原路径认、不算光盘分轨,同数组建的那份。
    public mutating func append(
        id: String, filePath: String, isCueTrack: Bool, isDiscImageTrack: Bool, isLibraryRow: Bool,
        ofThisSource: Bool = true
    ) {
        if let position = positionByID[id] {
            if isLibraryRow, flags[Int(position)] & Self.libraryRow == 0 {
                flags[Int(position)] |= Self.libraryRow
                libraryRowCount += 1
            }
            return
        }
        let position = Int32(ids.count)
        ids.append(id)
        paths.append(filePath)
        var flag: UInt8 = 0
        if isCueTrack { flag |= Self.cueTrack }
        if isDiscImageTrack, ofThisSource { flag |= Self.discImageTrack }
        if isLibraryRow {
            flag |= Self.libraryRow
            libraryRowCount += 1
        }
        flags.append(flag)
        positionByID[id] = position
        if matchesOriginalPaths, ofThisSource, !isCueTrack {
            register(position, atOriginalPath: filePath)
        }
    }

    /// 同一路径上第二首起就谁都不认,第三首也一样。
    private mutating func register(_ position: Int32, atOriginalPath path: String) {
        guard let first = positionByOriginalPath.updateValue(position, forKey: path) else { return }
        positionByOriginalPath[path] = -1
        positionsBySharedPath[path, default: [first]].append(position)
    }

    public mutating func append(_ song: Song, isLibraryRow: Bool) {
        append(id: song.id, filePath: song.filePath, isCueTrack: song.isCueTrack, isDiscImageTrack: song.isDiscImageTrack,
               isLibraryRow: isLibraryRow, ofThisSource: song.sourceID == sourceID)
    }

    public func position(of id: String) -> Int? { positionByID[id].map(Int.init) }
    public func contains(_ id: String) -> Bool { positionByID[id] != nil }
    public func isCueTrack(at position: Int) -> Bool { flags[position] & Self.cueTrack != 0 }
    public func isDiscImageTrack(at position: Int) -> Bool { flags[position] & Self.discImageTrack != 0 }
    public func isLibraryRow(at position: Int) -> Bool { flags[position] & Self.libraryRow != 0 }

    public func originalFilePath(forID id: String) -> String? {
        positionByID[id].map { paths[Int($0)] }
    }

    public func songID(forOriginalPath path: String) -> String? {
        guard let position = positionByOriginalPath[path], position >= 0 else { return nil }
        return ids[Int(position)]
    }

    /// 只认字节完全相同的路径。同一个目录里另有一个只差写法的文件时用(`songID(forOriginalPath:)` 分不开这两个)。
    public func songID(forExactPath path: String) -> String? {
        guard let position = positionByOriginalPath[path] else { return nil }
        if position >= 0 { return paths[Int(position)].utf8.elementsEqual(path.utf8) ? ids[Int(position)] : nil }
        let exact = (positionsBySharedPath[path] ?? []).filter { paths[Int($0)].utf8.elementsEqual(path.utf8) }
        return exact.count == 1 ? ids[Int(exact[0])] : nil
    }

    /// 曲库里的行的 id,按位置先后。
    public func forEachLibraryID(_ body: (String) throws -> Void) rethrows {
        for position in ids.indices where flags[position] & Self.libraryRow != 0 { try body(ids[position]) }
    }

    /// 要删的这些里面，同一张整轨镜像还留着别的分轨的 CUE 分轨：路径、删几轨、留几轨，按路径排。整张一起没了是文件没了，
    /// 不在这里；只少几轨多半是哪一步没认出来，扫描据此记一行日志。没有 CUE 分轨要删时不看整张表。
    public func partlyRemovedCueImages(removing ids: Set<String>) -> [(path: String, removed: Int, kept: Int)] {
        var removed: [String: Int] = [:]
        for id in ids {
            guard let row = position(of: id), isLibraryRow(at: row), isCueTrack(at: row) else { continue }
            removed[paths[row], default: 0] += 1
        }
        guard !removed.isEmpty else { return [] }
        var kept: [String: Int] = [:]
        for row in self.ids.indices where isLibraryRow(at: row) && isCueTrack(at: row) {
            guard removed[paths[row]] != nil, !ids.contains(self.ids[row]) else { continue }
            kept[paths[row], default: 0] += 1
        }
        return kept.keys.sorted().map { (path: $0, removed: removed[$0] ?? 0, kept: kept[$0] ?? 0) }
    }

    /// 走查开始前改过路径的行(旧根目录修正):之后「原路径」按改过的答,与修正过的数组建出来的相同。
    public mutating func overridePath(id: String, filePath: String) {
        guard let position = positionByID[id].map(Int.init) else { return }
        let previous = paths[position]
        // 只改了 Unicode 写法也算改:`!=` 看不出来,按字节认路径的会一直拿旧写法比。
        guard !previous.utf8.elementsEqual(filePath.utf8) else { return }
        paths[position] = filePath
        guard matchesOriginalPaths, flags[position] & Self.cueTrack == 0 else { return }
        // 按原路径的那张表照修正过的路径重建这两处:旧路径上剩下的、新路径上已有的都要重新数。
        for path in [previous, filePath] {
            positionByOriginalPath[path] = nil
            positionsBySharedPath[path] = nil
            for (other, otherPath) in paths.enumerated() where otherPath == path && flags[other] & Self.cueTrack == 0 {
                register(Int32(other), atOriginalPath: path)
            }
        }
    }
}

public extension ScanExistingSongs {
    /// 扫描开始时这个路径上的 CUE 分轨，按切点先后。
    func cueTracks(atPath path: String, sourceID: String) -> [Song] {
        let tracks = catalog?.cueTracks(atPath: path)
            ?? startingSongs.filter { $0.sourceID == sourceID && $0.filePath == path && $0.isCueTrack }
        return tracks.sorted { ($0.cueStartTime ?? 0, $0.id) < ($1.cueStartTime ?? 0, $1.id) }
    }
}

/// 走查在曲库目录上问「这个源扫描开始时已有的歌」(S7f,歌曲模型不在内存里时):认不认得、原路径、按原路径认 id 由
/// `ScanStartIndex`(目录的一个版本)答;整首歌按需现取 —— 进一个目录先取这个目录的行(`prepareDirectory`),别处按 id
/// 点查;路上还没提交到目录的改动先看待写登记。内存里定下开始样子的(续扫带回来的行、本机删掉的分段、旧根目录修正过的)
/// 优先。
///
/// 现取的是取的那一刻的样子:走查开始之后别处(补读、改标签)改过的行,这里拿到的是改过的那一份;歌曲模型在内存里时
/// 走查拿的是开始时那一份,提交时由 `addSongs` 合并到库里此刻那一行上(P3-design 20aa)。
/// 读目录出错时记下(`failure`),下一次进目录、走查收尾时抛出:答不了不当成「没有」。
public final class ScanExistingSongsFromCatalog: @unchecked Sendable {
    /// 目录此刻不能像内存那样答(停止跟写、整份替换还没镜像到)。
    public enum ReadError: Error { case catalogStoppedFollowing }

    public private(set) var start: ScanStartIndex
    private let catalog: LibraryCatalog
    private let pendingWrites: LibraryPendingSongWrites
    // crash-pattern: allow library-array-property 续扫带回来的行、本机删掉的分段与旧根目录修正过的行,以 checkpoint 与本机移除表为界
    private var overrides: [String: Song] = [:]
    // crash-pattern: allow library-array-property 只有走查正在处理的那一个目录的行(至多物化上限)
    private var directoryRows: [String: Song] = [:]
    private var discTracksByPath: [String: [Song]] = [:]
    /// 开始时光盘镜像分轨所在的路径 → 位置(第一次问时从标记建,只收分轨,很少)。
    private var discPositionsByPath: [String: [Int]]?
    /// 同上，CUE 分轨所在的整轨路径 → 位置。
    private var cuePositionsByPath: [String: [Int]]?
    public private(set) var failure: Error?
    /// 点查过几次(诊断与测试)。
    public private(set) var pointReads = 0

    public init(start: ScanStartIndex, overrides: [Song], catalog: LibraryCatalog, pendingWrites: LibraryPendingSongWrites) {
        self.start = start
        self.catalog = catalog
        self.pendingWrites = pendingWrites
        for song in overrides where self.overrides[song.id] == nil { self.overrides[song.id] = song }
    }

    var sourceID: String { start.sourceID }

    /// 开始时这一首的样子;开始时没有这首是 nil。读不出来时记下 `failure`,也是 nil。
    public func startSong(_ id: String) -> Song? {
        guard let position = start.position(of: id) else { return nil }
        if let song = overrides[id] { return song }
        if let song = directoryRows[id] { return song }
        do {
            pointReads += 1
            if !start.matchesOriginalPaths {
                // 服务器目录走查不进文件夹(`prepareDirectory`),按开始索引的位置一次预取一段,省下几万次逐首点查。
                try prefetchWindow(from: position)
                return directoryRows[id]
            }
            return try currentRow(id)
        } catch {
            if failure == nil { failure = error }
            return nil
        }
    }

    private func prefetchWindow(from position: Int) throws {
        guard pendingWrites.answersLikeMemory else { throw ScanExistingSongsFromCatalog.ReadError.catalogStoppedFollowing }
        let end = min(start.count, position + 512)
        let windowIDs = start.ids[position..<end].filter { overrides[$0] == nil }
        var byID: [String: Song] = [:]
        for song in try catalog.songs(ids: windowIDs).compactMap({ $0 }) where song.sourceID == sourceID {
            byID[song.id] = song
        }
        if !windowIDs.isEmpty, let lookups = pendingWrites.lookups(windowIDs) {
            for (id, lookup) in zip(windowIDs, lookups) {
                switch lookup {
                case .unknown: continue
                case .deleted: byID[id] = nil
                default: byID[id] = try currentRow(id)
                }
            }
        }
        directoryRows = byID
    }

    /// 目录里这一行此刻的样子(路上的改动先看待写登记);换到别的源的不算这个源的。
    private func currentRow(_ id: String) throws -> Song? {
        guard pendingWrites.answersLikeMemory else { throw ScanExistingSongsFromCatalog.ReadError.catalogStoppedFollowing }
        let song = try pendingWrites.resolve(id) { try catalog.song(id: $0) }
        return song?.sourceID == sourceID ? song : nil
    }

    /// 走查正在处理的那个目录里的歌(`prepareDirectory` 取来的)。
    var preparedDirectorySongs: Dictionary<String, Song>.Values { directoryRows.values }

    /// 走查开始前改过的行(旧根目录修正):开始时的样子按改过的算。
    public func overrideStartState(_ song: Song) {
        overrides[song.id] = song
        // 开始时没有的歌不在位置表里，加多少首都不用重建。
        if let known = start.originalFilePath(forID: song.id), !known.utf8.elementsEqual(song.filePath.utf8) { cuePositionsByPath = nil }
        start.overridePath(id: song.id, filePath: song.filePath)
        discPositionsByPath = nil
        discTracksByPath = [:]
    }

    /// 交给旧根目录修正(`SourceFileMovePlan.repairingLegacyRootMoves`)的那一份:候选是路径里没有斜杠的行(整首歌,
    /// 内存里定下的优先),再加上开始时已经占着某个修正目标路径的行(只带 id 与路径,修正据此跳过那一首)——
    /// 修正对这一份算出来的,与对整个源的歌曲数组算出来的相同。没有根目录、没有候选时为空。
    public func rootRepairInput(root: String?) -> [Song] {
        guard let root else { return [] }
        var candidates: [Song] = []
        // 先按路径筛(修正只认没有斜杠的音频文件名;按提供方条目 ID 存路径的源一首都不取),再按 id 取整首歌。
        for (position, path) in start.paths.enumerated() where !path.contains("/") && SourceFileBrowserPolicy.isAudioFileName(path) {
            if let song = startSong(start.ids[position]) { candidates.append(song) }
        }
        guard !candidates.isEmpty else { return [] }
        let base = root as NSString
        let targets = Set(candidates.map { base.appendingPathComponent($0.filePath) })
        var occupants: [Song] = []
        for (position, path) in start.paths.enumerated() where targets.contains(path) {
            occupants.append(Song(id: start.ids[position], title: "", fileFormat: .mp3, filePath: path, sourceID: sourceID))
        }
        return candidates + occupants
    }

    /// 开始时这个路径上的光盘镜像分轨,按开始时的先后。
    public func discTracks(atPath path: String) -> [Song]? {
        if let cached = discTracksByPath[path] { return cached.isEmpty ? nil : cached }
        if discPositionsByPath == nil {
            var positions: [String: [Int]] = [:]
            for position in start.paths.indices where start.isDiscImageTrack(at: position) {
                positions[start.paths[position], default: []].append(position)
            }
            discPositionsByPath = positions
        }
        var tracks: [Song] = []
        for position in discPositionsByPath?[path] ?? [] {
            if let song = startSong(start.ids[position]) { tracks.append(song) }
        }
        discTracksByPath[path] = tracks
        return tracks.isEmpty ? nil : tracks
    }

    /// 开始时路径满足 `contains` 的歌的 id,按开始时的先后(只看路径,不取整首歌)。
    func songIDs(where contains: (String) -> Bool) -> [String] {
        var result: [String] = []
        for (position, path) in start.paths.enumerated() where contains(path) { result.append(start.ids[position]) }
        return result
    }

    public func prepareDirectory(_ directory: String) throws {
        if let failure { throw failure }
        guard pendingWrites.answersLikeMemory else { throw ScanExistingSongsFromCatalog.ReadError.catalogStoppedFollowing }
        var byID: [String: Song] = [:]
        for song in try catalog.scanDirectorySongs(sourceID: sourceID, directory: directory)
        where start.contains(song.id) && overrides[song.id] == nil {
            byID[song.id] = song
        }
        // 路上还没提交到目录的改动盖在目录的行上(同按 id 读)。
        let keys = Array(byID.keys)
        if !keys.isEmpty, let lookups = pendingWrites.lookups(keys) {
            for (id, lookup) in zip(keys, lookups) {
                if case .unknown = lookup { continue }
                byID[id] = try currentRow(id)
            }
        }
        directoryRows = byID
        discTracksByPath = [:]
    }

    /// 开始时这个路径上的 CUE 分轨，按开始时的先后。同步索引丢了、或者还指向旧 ID 时按整轨路径找回它们。按开始索引找，
    /// 不按预读的目录找：网盘的路径只是一个文件 ID，看不出在哪个目录里。预读到的行照样不用再查。
    public func cueTracks(atPath path: String) -> [Song] {
        if cuePositionsByPath == nil {
            var positions: [String: [Int]] = [:]
            for position in start.paths.indices where start.isCueTrack(at: position) {
                positions[start.paths[position], default: []].append(position)
            }
            cuePositionsByPath = positions
        }
        return (cuePositionsByPath?[path] ?? []).compactMap { startSong(start.ids[$0]) }
            .filter { $0.isCueTrack && $0.filePath == path }
    }

    public func checkFailure() throws {
        if let failure { throw failure }
    }
}
