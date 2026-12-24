import Foundation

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
