import CoreFoundation
import Foundation

private protocol FnMusicLibraryItem: Sendable { var id: String { get } }

public struct FnMusicLibraryRequest: Sendable {
    public let method: String
    public let path: String
    public let queryItems: [URLQueryItem]
    public let body: [String: String]?
}

public struct FnMusicPlaylist: Sendable {
    public let id: String
    public let name: String
    public let coverReference: String?
    public let trackIDs: [String]
    public let tracks: [ExternalPlaylistTrack]
    /// 服务端列出的条数，读不出而跳过的也算在内：只要它大于 0，一首都没认出来也不能当成歌单被清空。
    public let reportedTrackCount: Int
    /// 明细里每首的完整曲目行，键是 `trackIDs` 里的 id。
    public let catalogTracks: [String: FnMusicCatalogTrack]

    /// 能按曲目 id 直接播的歌，和曲库扫描建出来的同一形态。曲库走查（`/track/list`）里没有的曲目
    /// 靠它也能播：飞牛音乐扩展这类插件只把在线歌曲塞进歌单、收藏，不进曲库，播放仍走 `/track/stream`。
    public func playableSongs(sourceID: String) -> [String: Song] {
        FnMusicCueTrackGroups.resolveInMemory(catalogTracks)
            .compactMapValues { $0.makeSong(sourceID: sourceID) }
    }
}

extension FnMusicPlaylist {
    fileprivate init(summary: FnMusicLibraryClient.Summary, tracks: FnMusicLibraryClient.PlaylistTracks) {
        self.init(id: summary.id, name: summary.name, coverReference: summary.coverReference,
                  trackIDs: tracks.ids, tracks: tracks.metadata, reportedTrackCount: tracks.listed,
                  catalogTracks: tracks.catalog)
    }
}

/// `isComplete == false` 表示有条目认不出被跳过了，这份清单不能证明哪首歌被取消了收藏。
public struct FnMusicFavoriteSnapshot: Sendable {
    public let trackIDs: [String]
    public let isComplete: Bool
    /// 清单里每首的完整曲目行，键是 `trackIDs` 里的 id；用法同 `FnMusicPlaylist.catalogTracks`。
    public let catalogTracks: [String: FnMusicCatalogTrack]

    public func playableSongs(sourceID: String) -> [String: Song] {
        FnMusicCueTrackGroups.resolveInMemory(catalogTracks)
            .compactMapValues { $0.makeSong(sourceID: sourceID) }
    }
}

/// 飞牛 `/track/list` 等接口常省略 CUE 分轨的 `startTime`，但 `/track/stream?guid=` 返回的是
/// 底层整轨文件（从 0:00 开始）。按同一整轨镜像聚合分轨，兼容 CD 首轨前隙（INDEX 00 / HTOA）、
/// DATA 首轨与毫秒舍入误差，必要时从专辑详情补齐缺失分轨后再推算起止时间。
/// 严格校验对不上时，`resolvedCatalog` 再按曲号顺序把各轨时长首尾相接估一次；
/// 没有起点的分轨播放时会从整轨开头放，每一首听起来都一样。
public struct FnMusicCueTrackGroups: Sendable {
    private static let maximumLeadingPregapSeconds: TimeInterval = 15.0

    private var images: [String: [FnMusicCatalogTrack]] = [:]
    private var imageOrder: [String] = []

    public init() {}

    private enum WholeImageDuration {
        case known(Int)
        case unknown
        case conflicting
    }

    /// 识别这一组 CUE 分轨共享的整轨总时长。
    /// 飞牛 1.1.19 会把 `audioSpec.duration` 填成每首分轨各自的 `duration`：只要文件大小没有互相冲突、
    /// `path` 也不是指向 `.cue` 的多文件索引，就把这种回显视为「未提供整轨总时长」而非多文件冲突。
    private static func wholeImageDuration(for tracks: [FnMusicCatalogTrack]) -> WholeImageDuration {
        let positiveFileSizes = Set(tracks.lazy.map(\.fileSize).filter { $0 > 0 })
        if positiveFileSizes.count > 1 { return .conflicting }

        let rawDurations = Set(tracks.compactMap(\.rawAudioDurationMilliseconds))
        let namesCueSheet = tracks.contains { track in
            guard let path = track.imagePath else { return false }
            return (path as NSString).pathExtension.caseInsensitiveCompare("cue") == .orderedSame
        }
        if namesCueSheet, rawDurations.count > 1 { return .conflicting }

        let explicitImageDurations = Set(tracks.compactMap(\.imageDurationMilliseconds))
        if explicitImageDurations.count > 1 { return .conflicting }
        if let explicit = explicitImageDurations.first {
            return rawDurations.count <= 1 ? .known(explicit) : .conflicting
        }
        return .unknown
    }

    private static func groupKey(for track: FnMusicCatalogTrack) -> String? {
        guard track.isCue else { return nil }
        if let path = track.imagePath, !path.isEmpty { return path }
        // 没有文件路径时按专辑加碟号分组：多碟专辑每张碟各是一个整轨，曲号各自从 1 排起。
        if let album = track.albumGUID, !album.isEmpty { return "album:\(album)#\(track.discNumber ?? 1)" }
        return nil
    }

    public mutating func buffer(_ track: FnMusicCatalogTrack) -> Bool {
        guard let key = Self.groupKey(for: track) else { return false }
        if images[key] == nil { imageOrder.append(key) }
        images[key, default: []].append(track)
        return true
    }

    public func resolvedCatalog(using library: FnMusicLibraryClient) async throws
        -> (tracks: [FnMusicCatalogTrack], complete: Bool) {
        let initial = resolvedTracks()
        var albums = Set(initial.lazy.filter { $0.cueStartTime == nil }.compactMap(\.albumGUID))
        for group in images.values {
            switch Self.wholeImageDuration(for: group) {
            case .known(let image):
                guard group.allSatisfy({ $0.durationMilliseconds != nil }) else {
                    albums.formUnion(group.compactMap(\.albumGUID))
                    continue
                }
                let listedDuration = group.reduce(0.0) { $0 + Double($1.durationMilliseconds ?? 0) }
                if Double(image) - listedDuration > 1_000.0 / 75 {
                    albums.formUnion(group.compactMap(\.albumGUID))
                }
            case .unknown:
                if group.contains(where: { $0.durationMilliseconds == nil }) {
                    albums.formUnion(group.compactMap(\.albumGUID))
                }
            case .conflicting:
                albums.formUnion(group.compactMap(\.albumGUID))
            }
        }
        guard !albums.isEmpty else {
            let settled = !initial.contains { $0.cueStartTime == nil }
            return (settled ? initial : resolvedTracks(estimatingUnmatched: true), true)
        }
        var merged = FnMusicCueTrackGroups()
        var bufferedByID: [String: FnMusicCatalogTrack] = [:]
        var orderedSeedIDs: [String] = []
        for key in imageOrder {
            for track in images[key] ?? [] where bufferedByID[track.guid] == nil {
                bufferedByID[track.guid] = track
                orderedSeedIDs.append(track.guid)
            }
        }
        var extraAlbumTracks: [FnMusicCatalogTrack] = []
        var failedAlbums = Set<String>()
        var complete = true
        for album in albums.sorted() {
            try Task.checkCancellation()
            do {
                let detailCueTracks = try await library.albumTracks(id: album).filter(\.isCue)
                for detailTrack in detailCueTracks {
                    if let existing = bufferedByID[detailTrack.guid] {
                        bufferedByID[detailTrack.guid] = Self.merging(existing: existing, detail: detailTrack)
                    }
                }
                for detailTrack in detailCueTracks where bufferedByID[detailTrack.guid] == nil {
                    let matchesSeedImage = orderedSeedIDs.contains { id in
                        guard let seed = bufferedByID[id], seed.albumGUID == album else { return false }
                        guard let seedPath = seed.imagePath, let detailPath = detailTrack.imagePath else { return true }
                        return seedPath == detailPath
                    }
                    if matchesSeedImage {
                        bufferedByID[detailTrack.guid] = detailTrack
                        extraAlbumTracks.append(detailTrack)
                    }
                }
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                failedAlbums.insert(album)
                complete = false
            }
        }
        for id in orderedSeedIDs {
            if let track = bufferedByID[id] { _ = merged.buffer(track) }
        }
        for track in extraAlbumTracks {
            _ = merged.buffer(track)
        }
        return (merged.resolvedTracks(estimatingUnmatched: true, failedAlbums: failedAlbums), complete)
    }

    /// `estimatingUnmatched` 为假时只认严格对上的时间线（时长之和与整轨相符，或只差首轨前隙）；
    /// 为真时，严格校验没过的整轨再按 `sequentialTimeline` 估一次。
    public func resolvedTracks(estimatingUnmatched: Bool = false) -> [FnMusicCatalogTrack] {
        resolvedTracks(estimatingUnmatched: estimatingUnmatched, failedAlbums: [])
    }

    private func resolvedTracks(
        estimatingUnmatched: Bool,
        failedAlbums: Set<String>
    ) -> [FnMusicCatalogTrack] {
        imageOrder.flatMap { key -> [FnMusicCatalogTrack] in
            let tracks = images[key] ?? []
            guard tracks.contains(where: { $0.cueStartTime == nil }) else { return tracks }
            let authoritativeAlbumSet = failedAlbums.isEmpty
                || tracks.allSatisfy { track in track.albumGUID.map { !failedAlbums.contains($0) } ?? false }
            return Self.matchedTimeline(tracks)
                ?? (estimatingUnmatched
                    ? Self.sequentialTimeline(tracks, authoritativeAlbumSet: authoritativeAlbumSet)
                    : nil)
                ?? tracks
        }
    }

    private static func matchedTimeline(_ tracks: [FnMusicCatalogTrack]) -> [FnMusicCatalogTrack]? {
        let imageMilliseconds: Int?
        switch wholeImageDuration(for: tracks) {
        case .known(let ms): imageMilliseconds = ms
        case .unknown: imageMilliseconds = nil
        case .conflicting: return nil
        }
        let imageSeconds = imageMilliseconds.map { Double($0) / 1_000 }
        let ordered = tracks.sorted {
            ($0.cueTrackIndex ?? $0.trackNumber ?? 0) < ($1.cueTrackIndex ?? $1.trackNumber ?? 0)
        }
        var indices: [Int] = []
        var segmentMilliseconds: [Int] = []
        for track in ordered {
            guard let number = track.cueTrackIndex ?? track.trackNumber, number > 0,
                  let ms = track.durationMilliseconds, ms > 0,
                  indices.last.map({ number > $0 }) ?? true else { return nil }
            indices.append(number)
            segmentMilliseconds.append(ms)
        }
        let contiguousFromOne = indices.enumerated().allSatisfy { $0.element == $0.offset + 1 }
        let contiguous = indices.count >= 2
            && zip(indices, indices.dropFirst()).allSatisfy { $1 - $0 == 1 }
        let totalMilliseconds = segmentMilliseconds.reduce(0, +)
        let totalDuration = Double(totalMilliseconds) / 1_000
        let roundingTolerance = max(1.5, Double(ordered.count) * 0.025)
        let initialOffsetMilliseconds: Int
        if let imageMilliseconds, let imageSeconds {
            let gap = imageSeconds - totalDuration
            if abs(gap) <= roundingTolerance, contiguousFromOne || contiguous {
                initialOffsetMilliseconds = 0
            } else if gap > roundingTolerance,
                      gap <= Self.maximumLeadingPregapSeconds,
                      contiguousFromOne,
                      ordered.count >= 2 {
                initialOffsetMilliseconds = imageMilliseconds - totalMilliseconds
            } else {
                return nil
            }
        } else if contiguousFromOne, ordered.count >= 2 {
            initialOffsetMilliseconds = 0
        } else {
            return nil
        }

        var resolved: [FnMusicCatalogTrack] = []
        resolved.reserveCapacity(ordered.count)
        var elapsedMilliseconds: Int? = initialOffsetMilliseconds
        var elapsed = Double(initialOffsetMilliseconds) / 1_000
        for (index, var track) in ordered.enumerated() {
            let start = track.cueStartTime ?? (elapsedMilliseconds.map { Double($0) / 1_000 } ?? elapsed)
            guard abs(start - elapsed) <= roundingTolerance else { return nil }
            track.cueStartTime = start
            let nextMilliseconds = (track.cueStartTime == nil ? nil : elapsedMilliseconds)
                .flatMap { track.cueEndTime == nil ? $0 + segmentMilliseconds[index] : nil }
            var end: TimeInterval
            if let explicitEnd = track.cueEndTime {
                end = explicitEnd
                elapsedMilliseconds = nil
            } else if track.cueStartTime == elapsed, let currentMs = elapsedMilliseconds {
                let targetMs = currentMs + segmentMilliseconds[index]
                end = Double(targetMs) / 1_000
                elapsedMilliseconds = targetMs
            } else {
                end = start + Double(segmentMilliseconds[index]) / 1_000
                elapsedMilliseconds = nextMilliseconds
            }
            if let imageSeconds, index == ordered.count - 1, abs(end - imageSeconds) <= roundingTolerance {
                end = imageSeconds
            } else if let imageSeconds, end > imageSeconds, end - imageSeconds <= roundingTolerance {
                end = imageSeconds
            }
            guard end > start else { return nil }
            track.cueEndTime = end
            elapsed = end
            resolved.append(track)
        }
        if let imageSeconds {
            guard abs(elapsed - imageSeconds) <= roundingTolerance else { return nil }
        }
        return resolved
    }

    /// 严格校验对不上时的估算：专辑详情已凑齐同一整轨镜像的分轨且各轨时长、曲号都有时，
    /// 按（碟号、曲号）顺序把各轨时长首尾相接，从整轨 0:00 排起，兼容多碟连号（如 CD2 16..30）、
    /// 首轨 DATA 跳过（2..N）、0 起始曲号、刮削跳号及同目录双编码 CUE 重复索引。
    /// 若专辑详情拉取失败（仅握有歌单/收藏的局部子集），仍要求从曲号 1 起连续才估算，避免缺前序曲目时错位。
    private static func sequentialTimeline(
        _ tracks: [FnMusicCatalogTrack],
        authoritativeAlbumSet: Bool = true
    ) -> [FnMusicCatalogTrack]? {
        let imageSeconds: TimeInterval?
        switch wholeImageDuration(for: tracks) {
        case .known(let ms): imageSeconds = Double(ms) / 1_000
        case .unknown: imageSeconds = nil
        case .conflicting: return nil
        }
        guard !tracks.isEmpty,
              tracks.allSatisfy({ ($0.durationMilliseconds ?? 0) > 0 && ($0.cueTrackIndex ?? $0.trackNumber ?? -1) >= 0 })
        else { return nil }

        let ordered = tracks.enumerated().sorted { lhs, rhs in
            let lDisc = lhs.element.discNumber ?? 1
            let rDisc = rhs.element.discNumber ?? 1
            if lDisc != rDisc { return lDisc < rDisc }
            let lNum = lhs.element.cueTrackIndex ?? lhs.element.trackNumber ?? 0
            let rNum = rhs.element.cueTrackIndex ?? rhs.element.trackNumber ?? 0
            return lNum != rNum ? lNum < rNum : lhs.offset < rhs.offset
        }.map(\.element)

        if ordered.count == 1 {
            guard (ordered[0].cueTrackIndex ?? ordered[0].trackNumber) == 1 else { return nil }
            return placeSequentially(ordered, imageSeconds: imageSeconds)
        }
        let numberedFromOne = ordered.enumerated().allSatisfy { offset, track in
            (track.cueTrackIndex ?? track.trackNumber) == offset + 1
        }
        if !authoritativeAlbumSet {
            guard numberedFromOne else { return nil }
            return placeSequentially(ordered, imageSeconds: imageSeconds)
        }
        if let deduplicated = parallelCueSheetTimeline(ordered, imageSeconds: imageSeconds) {
            return deduplicated
        }
        return placeSequentially(ordered, imageSeconds: imageSeconds)
    }

    private static func slotKey(for track: FnMusicCatalogTrack) -> (disc: Int, number: Int) {
        (track.discNumber ?? 1, track.cueTrackIndex ?? track.trackNumber ?? 0)
    }

    private static func parallelCueSheetTimeline(
        _ ordered: [FnMusicCatalogTrack],
        imageSeconds: TimeInterval?
    ) -> [FnMusicCatalogTrack]? {
        struct SlotKey: Hashable { let disc: Int; let number: Int }
        var lanes: [[FnMusicCatalogTrack]] = []
        for track in ordered {
            let pair = slotKey(for: track)
            if let laneIndex = lanes.firstIndex(where: { lane in
                lane.last.map { slotKey(for: $0) < pair } ?? true
            }) {
                lanes[laneIndex].append(track)
            } else {
                lanes.append([track])
            }
        }
        guard lanes.count >= 2, lanes[0].count >= 2 else { return nil }
        let primaryByKey = Dictionary(uniqueKeysWithValues: lanes[0].map {
            let p = slotKey(for: $0); return (SlotKey(disc: p.disc, number: p.number), $0)
        })
        let isDuplicateSheet = lanes.dropFirst().allSatisfy { lane in
            !lane.isEmpty && lane.allSatisfy { track in
                let p = slotKey(for: track)
                guard let primary = primaryByKey[SlotKey(disc: p.disc, number: p.number)],
                      let lhs = primary.durationMilliseconds, let rhs = track.durationMilliseconds else { return false }
                return abs(lhs - rhs) <= 2_000
            }
        }
        guard isDuplicateSheet, let resolvedPrimary = placeSequentially(lanes[0], imageSeconds: imageSeconds) else {
            return nil
        }
        let windowsByKey = Dictionary(uniqueKeysWithValues: resolvedPrimary.map {
            let p = slotKey(for: $0); return (SlotKey(disc: p.disc, number: p.number), ($0.cueStartTime, $0.cueEndTime))
        })
        var resolved = resolvedPrimary
        for var track in lanes.dropFirst().joined() {
            let p = slotKey(for: track)
            guard let window = windowsByKey[SlotKey(disc: p.disc, number: p.number)] else { return nil }
            track.cueStartTime = track.cueStartTime ?? window.0
            track.cueEndTime = track.cueEndTime ?? window.1
            resolved.append(track)
        }
        return resolved
    }

    private static func placeSequentially(
        _ ordered: [FnMusicCatalogTrack],
        imageSeconds: TimeInterval?
    ) -> [FnMusicCatalogTrack]? {
        let roundingTolerance = max(1.5, Double(ordered.count) * 0.025)
        var resolved: [FnMusicCatalogTrack] = []
        resolved.reserveCapacity(ordered.count)
        var elapsedMilliseconds: Int? = 0
        var elapsed: TimeInterval = 0
        for var track in ordered {
            let ms = track.durationMilliseconds ?? 0
            let hadExplicitStart = track.cueStartTime != nil
            let start = track.cueStartTime ?? (elapsedMilliseconds.map { Double($0) / 1_000 } ?? elapsed)
            if let imageSeconds, start >= imageSeconds { return nil }
            var end: TimeInterval
            if let explicitEnd = track.cueEndTime {
                end = explicitEnd
                elapsedMilliseconds = nil
            } else if !hadExplicitStart, let currentMs = elapsedMilliseconds {
                let targetMs = currentMs + ms
                end = Double(targetMs) / 1_000
                elapsedMilliseconds = targetMs
            } else {
                end = start + Double(ms) / 1_000
                elapsedMilliseconds = nil
            }
            if let imageSeconds, end > imageSeconds {
                // 舍入误差以内的超出贴齐整轨结尾；超出更多说明这份列表和整轨对不上，不估。
                guard end - imageSeconds <= roundingTolerance else { return nil }
                end = imageSeconds
                elapsedMilliseconds = nil
            }
            guard end > start else { return nil }
            track.cueStartTime = start
            track.cueEndTime = end
            elapsed = end
            resolved.append(track)
        }
        return resolved
    }

    public static func resolveInMemory(_ catalog: [String: FnMusicCatalogTrack]) -> [String: FnMusicCatalogTrack] {
        guard catalog.values.contains(where: { $0.isCue && $0.cueStartTime == nil }) else { return catalog }
        var groups = FnMusicCueTrackGroups()
        for track in catalog.values where track.isCue { _ = groups.buffer(track) }
        var updated = catalog
        for track in groups.resolvedTracks() where updated[track.guid] != nil { updated[track.guid] = track }
        return updated
    }

    public static func resolveSubset(
        _ tracks: [FnMusicCatalogTrack],
        using library: FnMusicLibraryClient
    ) async throws -> [FnMusicCatalogTrack] {
        guard tracks.contains(where: { $0.isCue && $0.cueStartTime == nil }) else { return tracks }
        var groups = FnMusicCueTrackGroups()
        for track in tracks where track.isCue { _ = groups.buffer(track) }
        let resolvedByID = Dictionary(
            uniqueKeysWithValues: try await groups.resolvedCatalog(using: library).tracks.map { ($0.guid, $0) }
        )
        return tracks.map { resolvedByID[$0.guid] ?? $0 }
    }

    /// 给扫描日志用：还没有起点的 CUE 分轨有几首、分在几个整轨里，各整轨卡在哪一步。
    /// 只有计数，不带路径和标题；全部定位时返回 nil。
    public static func unlocatedSummary(_ tracks: [FnMusicCatalogTrack]) -> String? {
        var groups = FnMusicCueTrackGroups()
        var count = 0
        var withoutImage = 0
        for track in tracks where track.isCue && track.cueStartTime == nil {
            count += 1
            if !groups.buffer(track) { withoutImage += 1 }
        }
        guard count > 0 else { return nil }
        var reasons: [String: Int] = [:]
        for key in groups.imageOrder {
            reasons[unlocatedReason(groups.images[key] ?? []), default: 0] += 1
        }
        let detail = reasons.keys.sorted().map { "\($0)=\(reasons[$0] ?? 0)" }.joined(separator: " ")
        return "tracks=\(count) images=\(groups.imageOrder.count) withoutImage=\(withoutImage) \(detail)"
    }

    private static func unlocatedReason(_ tracks: [FnMusicCatalogTrack]) -> String {
        if case .conflicting = wholeImageDuration(for: tracks) { return "imageDurationsDiffer" }
        if tracks.contains(where: { ($0.durationMilliseconds ?? 0) <= 0 }) { return "missingDuration" }
        let numbers = tracks.compactMap { $0.cueTrackIndex ?? $0.trackNumber }.sorted()
        if numbers.count < tracks.count { return "missingTrackNumber" }
        if numbers.enumerated().contains(where: { $0.element != $0.offset + 1 }) { return "numberingNotFromOne" }
        return "beyondImage"
    }

    private static func merging(
        existing: FnMusicCatalogTrack,
        detail: FnMusicCatalogTrack
    ) -> FnMusicCatalogTrack {
        if detail.cueStartTime != nil && existing.cueStartTime == nil { return detail }
        if existing.imagePath == nil && detail.imagePath != nil { return detail }
        if existing.imagePath?.contains("\u{1F}") == true, detail.imagePath?.contains("\u{1F}") == false { return detail }
        if existing.rawAudioDurationMilliseconds == nil && detail.rawAudioDurationMilliseconds != nil { return detail }
        if existing.fileSize <= 0 && detail.fileSize > 0 { return detail }
        if existing.discNumber == nil && detail.discNumber != nil { return detail }
        // 精简的曲目行（搜索等）可能不带曲号，没有曲号就排不进时间线。
        if (existing.cueTrackIndex ?? existing.trackNumber ?? 0) <= 0,
           (detail.cueTrackIndex ?? detail.trackNumber ?? 0) > 0 { return detail }
        return existing
    }
}

public struct FnMusicPlaylistSnapshot: Sendable {
    public let playlists: [FnMusicPlaylist]
    public let failedPlaylistIDs: Set<String>
    /// An unreadable index entry cannot prove that any existing playlist was deleted.
    public let isIndexComplete: Bool
}

/// Uses each platform's existing authenticated session. Only complete pages
/// may become authoritative mirrors or replace a user's favorite state.
public struct FnMusicLibraryClient: Sendable {
    private let load: @Sendable (FnMusicLibraryRequest) async throws -> Data
    /// 没有 `total` 时靠短页判尾，这条上限只防"服务端不分页、每页都满"的死循环。
    private static let pageLimit = 1_000

    public init(load: @escaping @Sendable (FnMusicLibraryRequest) async throws -> Data) {
        self.load = load
    }

    /// `onPlaylist` 每读全一个歌单就交出一个，调用方可以先显示，不必等整轮读完：
    /// 中继慢、App 半路被挂起时，已经读到的歌单不会跟着最慢的那个一起等。
    public func playlists(
        diagnosticLogger: (@Sendable (String) -> Void)? = nil,
        onPlaylist: (@Sendable (FnMusicPlaylist) async -> Void)? = nil
    ) async throws -> FnMusicPlaylistSnapshot {
        let runID = String(UUID().uuidString.prefix(8))
        let startedAt = Date()
        let log: @Sendable (String) -> Void = { diagnosticLogger?("FN playlists run=\(runID) \($0)") }
        var stage = "index"
        log("stage=index result=started")
        do {
            if diagnosticLogger != nil { try await logServerVersion(log) }
            let index = try await playlistIndex(diagnosticLogger: log)
            let summaries = index.summaries
            let result = index.isComplete ? "complete" : "partial"
            log("stage=index result=\(result) listed=\(index.listedCount) usable=\(summaries.count) invalid=\(index.invalidCount)")
            stage = "detail"
            var trackIDs: [String: PlaylistTracks] = [:]
            var exhaustedRequests = Set<String>()
            for attempt in 1...2 {
                for summary in summaries where trackIDs[summary.id] == nil && !exhaustedRequests.contains(summary.id) {
                    try Task.checkCancellation()
                    let context = "playlist=\(LogRedactionPolicy.digest(summary.id)) attempt=\(attempt) expected=\(summary.trackCount.map(String.init) ?? "unknown")"
                    let tracks: PlaylistTracks
                    do {
                        tracks = try await playlistTracks(summary, diagnosticLogger: { log("stage=detail-page \(context) \($0)") })
                    } catch {
                        if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                        if error is HTTPResponseFailure { exhaustedRequests.insert(summary.id) }
                        log("stage=detail result=failed \(context) \(LogRedactionPolicy.errorSummary(error))")
                        continue
                    }
                    trackIDs[summary.id] = tracks
                    log("stage=detail result=complete \(context) received=\(tracks.ids.count) id_shape=\(Self.identifierShape(tracks.ids.first))")
                    await onPlaylist?(FnMusicPlaylist(summary: summary, tracks: tracks))
                }
            }
            let playlists = summaries.compactMap { s in trackIDs[s.id].map { FnMusicPlaylist(summary: s, tracks: $0) } }
            let failed = Set(summaries.map(\.id).filter { trackIDs[$0] == nil }).union(index.failedIDs)
            log("stage=fetch result=\(result) listed=\(index.listedCount) detailed=\(playlists.count) failed=\(failed.count) index_complete=\(index.isComplete) invalid=\(index.invalidCount) elapsed_ms=\(Int(Date().timeIntervalSince(startedAt) * 1_000))")
            return FnMusicPlaylistSnapshot(playlists: playlists, failedPlaylistIDs: failed, isIndexComplete: index.isComplete)
        } catch {
            let result = OperationCancellationPolicy.isCancellation(error) ? "cancelled" : "failed"
            log("stage=\(stage) result=\(result) \(LogRedactionPolicy.errorSummary(error))")
            throw error
        }
    }

    /// 按 GUID 读一个歌单(名字、封面与曲目),往歌单里加歌前后各读一次。歌单清单不分页,
    /// 一次请求就能找到它;不在清单里就是被删了。
    public func playlist(id: String) async throws -> FnMusicPlaylist {
        let index = try await playlistIndex(diagnosticLogger: nil)
        guard let summary = index.summaries.first(where: { $0.id == id }) else {
            throw Self.invalidResponse("/playlist/list does not contain playlist \(id)")
        }
        return FnMusicPlaylist(summary: summary, tracks: try await playlistTracks(summary))
    }

    fileprivate struct PlaylistTracks {
        var ids: [String]
        var metadata: [ExternalPlaylistTrack]
        var listed: Int
        var catalog: [String: FnMusicCatalogTrack]
    }

    private func playlistTracks(
        _ summary: Summary,
        diagnosticLogger: (@Sendable (String) -> Void)? = nil
    ) async throws -> PlaylistTracks {
        let rows: Rows<Track> = try await pages(
            path: "/track/playlist-detail/list",
            query: [URLQueryItem(name: "playlistGUID", value: summary.id)],
            allowsDuplicates: true,
            diagnosticLogger: diagnosticLogger,
            parse: Track.init
        )
        let catalog = await resolvedCueCatalog(Self.catalogTracks(rows.items))
        return PlaylistTracks(ids: rows.items.map(\.id), metadata: rows.items.map(\.metadata), listed: rows.listed,
                              catalog: catalog)
    }

    private func resolvedCueCatalog(_ catalog: [String: FnMusicCatalogTrack]) async -> [String: FnMusicCatalogTrack] {
        let inMemory = FnMusicCueTrackGroups.resolveInMemory(catalog)
        guard inMemory.values.contains(where: { $0.isCue && $0.cueStartTime == nil }) else { return inMemory }
        guard let resolved = try? await FnMusicCueTrackGroups.resolveSubset(Array(inMemory.values), using: self) else {
            return inMemory
        }
        var updated = inMemory
        for track in resolved where updated[track.guid] != nil {
            updated[track.guid] = track
        }
        return updated
    }

    private static func catalogTracks(_ items: [Track]) -> [String: FnMusicCatalogTrack] {
        var catalog: [String: FnMusicCatalogTrack] = [:]
        for item in items where catalog[item.id] == nil {
            catalog[item.id] = item.catalog
        }
        return catalog
    }

    /// 单首未定位 CUE 分轨起播前按需查曲目元数据与所属专辑详情，返回同一整轨镜像全部已定位分轨。
    public func resolvedCueTracks(forTrackGUID trackGUID: String) async throws -> [FnMusicCatalogTrack] {
        let data = try await load(FnMusicLibraryRequest(
            method: "GET", path: "/track/metadata",
            queryItems: [URLQueryItem(name: "guid", value: trackGUID)], body: nil
        ))
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var trackJSON = (payload["track"] as? [String: Any]) ?? payload
        if trackJSON["audioSpec"] == nil, let topAudioSpec = payload["audioSpec"] {
            trackJSON["audioSpec"] = topAudioSpec
        }
        if trackJSON["isCue"] == nil { trackJSON["isCue"] = true }
        guard let seed = FnMusicCatalogTrack(json: trackJSON), seed.guid == trackGUID, seed.isCue else { return [] }
        if seed.cueStartTime != nil { return [seed] }
        var groups = FnMusicCueTrackGroups()
        guard groups.buffer(seed) else { return [] }
        return try await groups.resolvedCatalog(using: self).tracks.filter { $0.cueStartTime != nil }
    }

    func albumTracks(id: String) async throws -> [FnMusicCatalogTrack] {
        let rows: Rows<Track> = try await pages(
            path: "/track/album-detail/list",
            query: [URLQueryItem(name: "albumGUID", value: id), URLQueryItem(name: "sort", value: "trackNo,asc")],
            parse: Track.init
        )
        guard rows.listed == rows.items.count else { throw Self.invalidResponse("Incomplete album track list") }
        return rows.items.compactMap(\.catalog)
    }

    public func favorites(diagnosticLogger: (@Sendable (String) -> Void)? = nil) async throws -> [String] {
        try await favoriteSnapshot(diagnosticLogger: diagnosticLogger).trackIDs
    }

    public func favoriteSnapshot(diagnosticLogger: (@Sendable (String) -> Void)? = nil) async throws -> FnMusicFavoriteSnapshot {
        let runID = String(UUID().uuidString.prefix(8))
        let log: @Sendable (String) -> Void = { message in
            diagnosticLogger?("FN favorites run=\(runID) \(message)")
        }
        log("stage=fetch result=started")
        do {
            let rows: Rows<Track> = try await pages(path: "/favorite-track/list", diagnosticLogger: log, parse: Track.init)
            log("stage=fetch result=complete received=\(rows.items.count) id_shape=\(Self.identifierShape(rows.items.first?.id))")
            let catalog = await resolvedCueCatalog(Self.catalogTracks(rows.items))
            return FnMusicFavoriteSnapshot(trackIDs: rows.items.map(\.id), isComplete: rows.items.count == rows.listed,
                                           catalogTracks: catalog)
        } catch {
            let result = OperationCancellationPolicy.isCancellation(error) ? "cancelled" : "failed"
            log("stage=fetch result=\(result) \(LogRedactionPolicy.errorSummary(error))")
            throw error
        }
    }

    private func logServerVersion(_ log: @Sendable (String) -> Void) async throws {
        do {
            try Task.checkCancellation()
            let data = try await load(FnMusicLibraryRequest(method: "GET", path: "/sys/config", queryItems: [], body: nil))
            try Task.checkCancellation()
            let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            log("stage=server api=v1 server_version=\(Self.versionLabel(config?["serverVersion"])) media_version=\(Self.versionLabel(config?["mediasrvVersion"]))")
        } catch {
            if OperationCancellationPolicy.isCancellation(error) { throw error }
            log("stage=server result=unavailable \(LogRedactionPolicy.errorSummary(error))")
        }
    }

    private static func versionLabel(_ value: Any?) -> String {
        guard let value = value as? String, value.count <= 32 else { return "unknown" }
        let components = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(components.count), components.allSatisfy({
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return "unknown" }
        return value
    }

    /// 曲目 id 只放进请求正文、不拼路径，认法和曲库扫描、收藏清单一样：去首尾空白、非空就收。
    /// 原先另套文件名规则，清单里认得出的歌到写收藏时反被本地拦下，点收藏只报「不是曲目 id」（#330）。
    public func setFavorite(trackID rawTrackID: String, isFavorite: Bool) async throws -> FnMusicFavoriteSnapshot {
        let trackID = rawTrackID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trackID.isEmpty else { throw Self.invalidResponse("favorite id is empty") }
        let existing = try await favorites()
        if existing.contains(trackID) != isFavorite {
            try Task.checkCancellation()
            _ = try await load(FnMusicLibraryRequest(
                method: "POST",
                path: isFavorite ? "/favorite-track/create" : "/favorite-track/delete",
                queryItems: [], body: ["trackGUID": trackID]
            ))
        }
        let confirmed = try await favoriteSnapshot()
        guard confirmed.trackIDs.contains(trackID) == isFavorite else {
            throw Self.invalidResponse("favorite-track/list does not reflect the write to \(trackID) id_shape=\(Self.identifierShape(trackID))")
        }
        return confirmed
    }

    /// 歌单清单不分页：网页端不带 page/size 调 `/playlist/list`，只读 `list`。带着分页
    /// 参数去请求，服务端照单全给时条数正好是页大小整数倍就会多翻一页、拿到重复项报错。
    /// `total` 若给了仍要和条数对得上，免得截断的清单被当成权威镜像把本地歌单清空。
    private struct PlaylistIndex {
        var summaries: [Summary] = []
        var failedIDs: Set<String> = []
        var listedCount = 0
        var invalidCount = 0
        var isComplete: Bool { invalidCount == 0 }
    }

    private func playlistIndex(
        diagnosticLogger: (@Sendable (String) -> Void)?
    ) async throws -> PlaylistIndex {
        let path = "/playlist/list"
        try Task.checkCancellation()
        let data = try await load(FnMusicLibraryRequest(method: "GET", path: path, queryItems: [], body: nil))
        try Task.checkCancellation()
        let current = try Self.page(path: path, data: data)
        diagnosticLogger?("stage=index result=received received=\(current.list.count) reported_total=\(current.total.map(String.init) ?? "unknown")")
        if let total = current.total, total != current.list.count {
            throw Self.invalidResponse("\(path): \(current.list.count) items but total \(total)")
        }
        var seen: Set<String> = []
        var result = PlaylistIndex(listedCount: current.list.count)
        for (row, raw) in current.list.enumerated() {
            guard let json = raw as? [String: Any] else {
                result.invalidCount += 1
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) item=\(Self.fieldState(raw))")
                continue
            }
            let item: Summary
            do {
                item = try Summary(json)
            } catch {
                result.invalidCount += 1
                if let id = Self.playlistIdentifier(json["guid"]) { result.failedIDs.insert(id) }
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) \(Self.playlistFieldStates(json))")
                continue
            }
            guard seen.insert(item.id).inserted else {
                result.invalidCount += 1
                result.failedIDs.insert(item.id)
                diagnosticLogger?("stage=index result=invalid-item row=\(row + 1) reason=duplicate-id")
                continue
            }
            if item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                diagnosticLogger?("stage=index result=name-fallback row=\(row + 1) name=\(Self.fieldState(json["name"]))")
            }
            result.summaries.append(item)
        }
        let failedIDs = result.failedIDs
        result.summaries.removeAll { failedIDs.contains($0.id) }
        return result
    }

    private func pages<Item: FnMusicLibraryItem>(
        path: String,
        query: [URLQueryItem] = [],
        allowsDuplicates: Bool = false,
        diagnosticLogger: (@Sendable (String) -> Void)? = nil,
        parse: ([String: Any]) throws -> Item
    ) async throws -> Rows<Item> {
        var page = 1
        var pageSize = FnMusicPagingPolicy.pageSize
        // 歌单清单的 trackCount 与明细 total 可能不同；分页只以明细自身的总数为准。
        var total: Int?
        var result: [Item] = []
        var seen: Set<String> = []
        // 翻页与 total 按服务端给出的行数算；认不出的单行只跳过它自己。那一行本来就对不上
        // 本地曲库，拿整份歌单或收藏去陪葬反而让读得出的歌也同步不了。
        var received = 0
        var skipped = 0
        while true {
            try Task.checkCancellation()
            let data = try await load(FnMusicLibraryRequest(
                method: "GET", path: path,
                queryItems: query + [
                    URLQueryItem(name: "page", value: String(page)),
                    URLQueryItem(name: "size", value: String(pageSize)),
                ], body: nil
            ))
            try Task.checkCancellation()
            let current = try Self.page(path: path, data: data)
            if page == 1 {
                pageSize = FnMusicPagingPolicy.pageSize(firstPageCount: current.list.count, total: current.total)
            }
            diagnosticLogger?("page=\(page) received=\(current.list.count) accumulated=\(received) reported_total=\(current.total.map(String.init) ?? "unknown")")
            if let pageTotal = current.total {
                guard total == nil || total == pageTotal else {
                    throw Self.invalidResponse("\(path): total changed from \(total ?? -1) to \(pageTotal)")
                }
                total = pageTotal
            }
            received += current.list.count
            for (row, raw) in current.list.enumerated() {
                guard let json = raw as? [String: Any] else {
                    skipped += 1
                    diagnosticLogger?("page=\(page) result=invalid-item row=\(row + 1) item=\(Self.fieldState(raw)) action=skip")
                    continue
                }
                let item: Item
                do {
                    item = try parse(json)
                } catch {
                    skipped += 1
                    diagnosticLogger?("page=\(page) result=invalid-item row=\(row + 1) guid=\(Self.fieldState(json["guid"])) trackGUID=\(Self.fieldState(json["trackGUID"])) id=\(Self.fieldState(json["id"])) access=\(Self.accessState(json["accessStatus"])) action=skip")
                    continue
                }
                guard allowsDuplicates || seen.insert(item.id).inserted else {
                    throw Self.invalidResponse("\(path): repeated item \(item.id)")
                }
                result.append(item)
            }
            let finished: Bool
            if let total {
                guard received <= total else {
                    throw Self.invalidResponse("\(path): \(received) items exceed total \(total)")
                }
                finished = received == total
                guard finished || current.list.count == pageSize else {
                    throw Self.invalidResponse("\(path): page \(page) is short (\(current.list.count)) with total \(total)")
                }
            } else {
                // 没有 total 时短页就是末页；不分页、一次全给的清单也从这里返回。
                finished = current.list.count != pageSize
            }
            if finished {
                if skipped > 0 { diagnosticLogger?("result=skipped-items skipped=\(skipped) kept=\(result.count)") }
                return Rows(items: result, listed: received)
            }
            page += 1
            guard page <= Self.pageLimit else {
                throw Self.invalidResponse("\(path): more than \(Self.pageLimit) pages")
            }
        }
    }

    private struct Rows<Item> { var items: [Item]; var listed: Int }
    private struct Page { var list: [Any]; var total: Int? }

    private static func playlistFieldStates(_ json: [String: Any]) -> String {
        "guid=\(fieldState(json["guid"], playlistIdentifier: true)) name=\(fieldState(json["name"])) "
            + "id=\(fieldState(json["id"], identifier: true)) playlistGUID=\(fieldState(json["playlistGUID"], identifier: true)) "
            + "title=\(fieldState(json["title"])) trackCount=\(fieldState(json["trackCount"]))"
    }

    private static func fieldState(_ value: Any?, identifier: Bool = false, playlistIdentifier: Bool = false) -> String {
        guard let value else { return "missing" }
        if value is NSNull { return "null" }
        if let string = value as? String {
            if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "empty-string" }
            if playlistIdentifier { return Self.playlistIdentifier(string) == nil ? "invalid-string" : "string" }
            return identifier && !validID(string) ? "invalid-string" : "string"
        }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
        }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        return "other"
    }

    /// 只描述 id 的形状、不带内容（`hex32`、`len=40 chars=alnum,slash`），
    /// 歌单读出来却对不上曲库时，靠它认出服务端是不是换了 id 格式。
    private static func identifierShape(_ id: String?) -> String {
        guard let id, !id.isEmpty else { return "none" }
        let scalars = id.unicodeScalars
        if scalars.allSatisfy({ $0.properties.isASCIIHexDigit }) { return "hex\(scalars.count)" }
        let classes: [(String, (Unicode.Scalar) -> Bool)] = [
            ("alnum", { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.isASCIIHexDigit) }),
            ("dash", { $0 == "-" || $0 == "_" }),
            ("dot", { $0 == "." || $0 == ":" }),
            ("slash", { $0 == "/" || $0 == "\\" }),
            ("space", { $0.properties.isWhitespace }),
            ("control", { CharacterSet.controlCharacters.contains($0) }),
        ]
        var present = classes.filter { scalars.contains(where: $0.1) }.map(\.0)
        if scalars.contains(where: { scalar in !classes.contains { $0.1(scalar) } }) { present.append("other") }
        return "len=\(scalars.count) chars=\(present.joined(separator: ","))"
    }

    private static func accessState(_ value: Any?) -> String {
        switch integer(value) {
        case 0: "available"
        case 1, 3: "missing"
        case 2, 4: "permission-denied"
        default: "unknown"
        }
    }

    /// 飞牛的分页对象是 `{list, total}`；空集合时 `list` 为 `null`，不分页清单可省略 `total`。
    private static func page(path: String, data: Data) throws -> Page {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw invalidResponse("\(path): page is not an object")
        }
        var page = Page(list: [], total: nil)
        if let raw = object["list"], !(raw is NSNull) {
            guard let list = raw as? [Any] else { throw invalidResponse("\(path): list is not an array") }
            page.list = list
        }
        if let raw = object["total"], !(raw is NSNull) {
            guard let total = integer(raw), total >= 0 else { throw invalidResponse("\(path): total is not a count") }
            page.total = total
        }
        return page
    }

    /// 曲目 id 只拿去对本地曲库、不拼路径，取法要和曲库扫描（`FnMusicCatalogTrack`）一致：
    /// 去首尾空白、非空就收。原先另套文件名规则，飞牛 1.0.10 上曲库照收的 guid 到了歌单明细、
    /// 收藏里被判无效，一首不过整份歌单作废，歌单和收藏一个都同步不下来。
    private struct Track: FnMusicLibraryItem {
        let id: String
        let metadata: ExternalPlaylistTrack
        let catalog: FnMusicCatalogTrack?
        init(_ json: [String: Any]) throws {
            guard let id = fnMusicFirstNonemptyString(json, keys: ["guid", "trackGUID", "id"]) else {
                throw FnMusicLibraryClient.invalidResponse("track without a usable guid")
            }
            self.id = id
            let track = FnMusicCatalogTrack(json: json)
            catalog = track
            metadata = ExternalPlaylistTrack(
                title: fnMusicFirstNonemptyString(json, keys: ["title", "trackTitle", "name", "filename"]) ?? "",
                artists: track?.artistNames ?? [],
                album: track?.albumName,
                duration: track?.durationMilliseconds.flatMap { $0 > 0 ? Double($0) / 1_000 : nil },
                externalID: id
            )
        }
    }

    fileprivate struct Summary: FnMusicLibraryItem {
        let id: String
        let name: String
        let coverReference: String?
        let trackCount: Int?

        init(_ json: [String: Any]) throws {
            guard let id = FnMusicLibraryClient.playlistIdentifier(json["guid"]) else {
                throw FnMusicLibraryClient.invalidResponse("playlist without guid or name")
            }
            self.id = id
            self.name = json["name"] as? String ?? ""
            trackCount = FnMusicLibraryClient.integer(json["trackCount"])
            if let trackCount, trackCount < 0 { throw FnMusicLibraryClient.invalidResponse("negative trackCount") }
            if let rawCount = json["trackCount"], !(rawCount is NSNull), trackCount == nil {
                throw FnMusicLibraryClient.invalidResponse("trackCount is not a count")
            }
            coverReference = FnMusicLibraryClient.identifier(json["coverId"]).map {
                FnMusicAPIProtocol.coverReference(coverID: $0, revision: FnMusicLibraryClient.integer(json["updatedAt"]))
            }
        }
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, validID(value) else { return nil }
        return value
    }

    /// Playlist IDs are opaque query values, never filesystem components.
    /// Preserve whitespace, separators and Unicode format characters exactly.
    private static func playlistIdentifier(_ value: Any?) -> String? {
        guard let value = value as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return value
    }

    private static func validID(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.contains("/")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? String { return Int(value) }
        if let value = value as? NSNumber,
           CFGetTypeID(value) != CFBooleanGetTypeID(),
           value.doubleValue == Double(value.intValue) { return value.intValue }
        return nil
    }

    /// `reason` 是给日志看的英文技术说明，跟在本地化文案后面：同一句「响应不是有效的
    /// 飞牛音乐 JSON」曾经把"空列表是 null"和"真的坏了"混在一起，三天都没人看得出来。
    private static func invalidResponse(_ reason: String) -> FnMusicServiceError {
        .invalidResponse(PMString("error.catalog.invalidFnMusicJSON") + " [\(reason)]")
    }
}
