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

    /// 时间轴和文件都已按播放顺序排好。一次走完两者，跳过跨文件、一轨多章和未覆盖整轨的标记。
    func alignedChapterTitles(key: (String) -> String = { $0 }) -> [String: String] {
        guard !chapters.isEmpty else { return [:] }
        let tolerance = Self.chapterBoundaryTolerance
        var titles: [String: String] = [:]
        var offset: TimeInterval = 0
        var next = 0
        for file in audioFiles {
            guard file.duration.isFinite, file.duration > 0, next < chapters.count else { break }
            let start = offset
            offset += file.duration
            while next < chapters.count, chapters[next].start < start - tolerance { next += 1 }
            let first = next
            while next < chapters.count, chapters[next].start < offset - tolerance { next += 1 }
            guard next == first + 1 else { continue }
            let chapter = chapters[first]
            guard abs(chapter.start - start) <= tolerance, chapter.end >= chapter.start, !chapter.title.isEmpty,
                  first == 0 || chapters[first - 1].end <= start + tolerance else { continue }
            let end = chapter.end > chapter.start ? chapter.end
                : (next < chapters.count ? chapters[next].start : bookDuration)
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
