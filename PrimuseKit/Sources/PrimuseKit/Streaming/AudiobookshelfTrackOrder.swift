import Foundation

/// 一本 Audiobookshelf 书里各音频文件的先后，以及每个文件在曲库里记的曲号、碟号。
///
/// 服务端的 `index` 为准：它是服务端按碟号、曲号、文件名排好的顺序，用户在服务端手动调过的顺序也记在这里，
/// 服务端自己的播放器和整本书的时间轴（进度、章节换算）都按它。曲库各处（有声书页、文件夹、队列、车机、电视）
/// 按碟号、曲号排，所以记进曲库的曲号、碟号必须排出同一个顺序。
public enum AudiobookshelfTrackOrder {
    /// 文件的先后：每个文件都有各不相同的 `index`（从 1 起）时按它；没有时碟号 + 曲号能把每个文件排开就按它；
    /// 再不行按文件名（含子文件夹）的自然顺序，「2」在「10」前面。条件都一样的保持服务端给的先后。
    public static func ordered(_ files: [AudiobookshelfAudioFile]) -> [AudiobookshelfAudioFile] {
        guard files.count > 1 else { return files }
        let positions = Array(files.indices)
        if indexesPlaceEveryFile(files) {
            return positions.sorted { lhs, rhs in
                files[lhs].index != files[rhs].index ? files[lhs].index < files[rhs].index : lhs < rhs
            }.map { files[$0] }
        }
        if let places = tagPlaces(files), Set(places).count == places.count {
            return positions.sorted { lhs, rhs in
                places[lhs] != places[rhs] ? places[lhs] < places[rhs] : lhs < rhs
            }.map { files[$0] }
        }
        let names = files.map { $0.relPath ?? $0.fileName ?? "" }
        return positions.sorted { lhs, rhs in
            let order = names[lhs].localizedStandardCompare(names[rhs])
            return order != .orderedSame ? order == .orderedAscending : lhs < rhs
        }.map { files[$0] }
    }

    /// `ordered` 排好的文件各自记进曲库的曲号与碟号。标签（或文件名）里的碟号、曲号齐全且按这个顺序递增时原样保留，
    /// 分碟的书照样分碟显示；缺了、重复了或先后对不上，就按顺序从 1 编号，碟号统一记成 1（没有一个文件带碟号时不记），
    /// 这样按碟号、曲号排出来的就是服务端的顺序。
    public static func numbers(for ordered: [AudiobookshelfAudioFile]) -> [(track: Int, disc: Int?)] {
        if let places = tagPlaces(ordered), zip(places, places.dropFirst()).allSatisfy({ $0 < $1 }) {
            return ordered.map { (track: $0.trackNumber ?? 0, disc: $0.discNumber) }
        }
        let disc: Int? = ordered.contains { $0.discNumber != nil } ? 1 : nil
        return ordered.indices.map { (track: $0 + 1, disc: disc) }
    }

    private struct Place: Hashable, Comparable {
        let disc: Int
        let track: Int

        static func < (lhs: Place, rhs: Place) -> Bool {
            lhs.disc != rhs.disc ? lhs.disc < rhs.disc : lhs.track < rhs.track
        }
    }

    /// 服务端从 1 起编 `index`；缺了（读成 0）或重复就不能拿它排。
    private static func indexesPlaceEveryFile(_ files: [AudiobookshelfAudioFile]) -> Bool {
        var seen = Set<Int>()
        return files.allSatisfy { $0.index > 0 && seen.insert($0.index).inserted }
    }

    /// 每个文件的碟号（没有或不是正数算第 1 碟，与 `AlbumTrackOrder` 同一口径）与曲号；有文件没有正的曲号时为 nil。
    private static func tagPlaces(_ files: [AudiobookshelfAudioFile]) -> [Place]? {
        var places: [Place] = []
        places.reserveCapacity(files.count)
        for file in files {
            guard let track = file.trackNumber, track > 0 else { return nil }
            places.append(Place(disc: max(1, file.discNumber ?? 1), track: track))
        }
        return places
    }
}

extension AudiobookshelfCatalogItem {
    static let chapterBoundaryTolerance: TimeInterval = 0.5
    /// 一章和它那个文件的时长最多差多少还算同一段：整秒记时、重新探测时长都在这以内。
    static let pairedChapterLengthTolerance: TimeInterval = 2

    /// 各文件在**章节时间轴**上占的那一段，切章节和对章节名都用它。
    ///
    /// 章节的起点和文件的时长是服务端分别记下的，每个文件差几毫秒，累加一百多个文件就超过
    /// `chapterBoundaryTolerance`：拿累加的时长去切，上一章的结尾会混进这个文件。所以逐个文件对齐，
    /// 边界上有章节起点就以它为准，差值带到后面的文件。听书进度仍按 `tracks` 换算，服务端记进度用的是文件时长。
    var chapterTracks: [AudiobookshelfTrack] {
        let files = tracks
        guard files.count > 1, !chapters.isEmpty else { return files }
        let edges = pairedChapterEdges(files) ?? followedChapterEdges(files)
        return files.enumerated().map { index, file in
            AudiobookshelfTrack(
                ino: file.ino, startOffset: edges[index],
                duration: file.duration > 0 ? max(0, edges[index + 1] - edges[index]) : 0
            )
        }
    }

    /// 一章正好一个文件的书：条数相同，每一章都和同一位置的文件一样长，累计差多少都按位置对应。
    private func pairedChapterEdges(_ files: [AudiobookshelfTrack]) -> [TimeInterval]? {
        guard files.count == chapters.count, abs(chapters[0].start) <= Self.chapterBoundaryTolerance else { return nil }
        var edges: [TimeInterval] = [0]
        edges.reserveCapacity(files.count + 1)
        for (index, file) in files.enumerated() {
            let chapter = chapters[index]
            let end = index + 1 < chapters.count ? chapters[index + 1].start
                : (chapter.end > chapter.start ? chapter.end : chapter.start + file.duration)
            guard file.duration > 0,
                  abs(end - chapter.start - file.duration) <= Self.pairedChapterLengthTolerance else { return nil }
            edges.append(end)
        }
        return edges
    }

    /// 其余的书（一个文件几章、一章跨几个文件）：从前往后走一遍，文件边界附近有章节起点就对齐到它，
    /// 没有说明这一章跨了过去，沿用前面累计的差值。每跨过一个文件，差值就可能多走一步，找起点的范围跟着放宽，
    /// 免得一章跨了几个文件以后再也对不回来。
    private func followedChapterEdges(_ files: [AudiobookshelfTrack]) -> [TimeInterval] {
        var edges: [TimeInterval] = [0]
        edges.reserveCapacity(files.count + 1)
        var drift: TimeInterval = 0
        var reach = Self.chapterBoundaryTolerance
        var next = 0
        for file in files.dropLast() {
            let end = file.startOffset + file.duration
            while next < chapters.count, chapters[next].start < end + drift - reach { next += 1 }
            let near = chapters[next...].prefix(while: { $0.start <= end + drift + reach })
            if let edge = near.min(by: { abs($0.start - end - drift) < abs($1.start - end - drift) }) {
                drift = edge.start - end
                reach = Self.chapterBoundaryTolerance
            } else {
                reach = min(reach + Self.chapterBoundaryTolerance, Self.pairedChapterLengthTolerance)
            }
            edges.append(end + drift)
        }
        return edges + files.suffix(1).map { $0.startOffset + $0.duration + drift }
    }

    /// 时间轴和文件都已按播放顺序排好。一次走完两者，跳过跨文件、一轨多章和未覆盖整轨的标记。
    func alignedChapterTitles(key: (String) -> String = { $0 }) -> [String: String] {
        guard !chapters.isEmpty else { return [:] }
        let tolerance = Self.chapterBoundaryTolerance
        let files = chapterTracks
        let bookEnd = files.last.map { $0.startOffset + $0.duration } ?? 0
        var titles: [String: String] = [:]
        var next = 0
        for file in files {
            guard file.duration.isFinite, file.duration > 0, next < chapters.count else { break }
            let start = file.startOffset, offset = start + file.duration
            while next < chapters.count, chapters[next].start < start - tolerance { next += 1 }
            let first = next
            while next < chapters.count, chapters[next].start < offset - tolerance { next += 1 }
            guard next == first + 1 else { continue }
            let chapter = chapters[first]
            guard abs(chapter.start - start) <= tolerance, chapter.end >= chapter.start, !chapter.title.isEmpty,
                  first == 0 || chapters[first - 1].end <= start + tolerance else { continue }
            let end = chapter.end > chapter.start ? chapter.end
                : (next < chapters.count ? chapters[next].start : bookEnd)
            guard abs(end - offset) <= tolerance else { continue }
            titles[key(file.ino)] = chapter.title
        }
        return titles
    }

    /// 已入库的书可能还存着文件名。用本次播放已经取得的书目补齐目录，按稳定 ID 匹配手动排序后的行。
    public func playbackChapters(
        for kind: AudiobookshelfAPIProtocol.TrackKind, sourceID: String,
        songID: (String) -> String = { $0 }
    ) -> SpokenWordServerChapters {
        let marks = chapters(for: kind)
        guard case .file = kind else { return .init(chapters: marks, isEpisode: true) }
        guard audioFiles.count <= LibraryScale.maxMaterializedRows else { return .init(chapters: marks) }
        let titles = alignedChapterTitles { ino in
            songID(AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: id, kind: .file(ino: ino)))
        }
        return .init(chapters: marks, fileTitles: titles)
    }
}
