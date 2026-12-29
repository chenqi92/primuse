import Foundation

public enum SpokenChapterImport {
    public enum Failure: Error, Equatable, Sendable {
        case tooLarge, invalidFormat, invalidTimeline, empty
    }

    public static let maximumBytes = 2 * 1_024 * 1_024
    public static let maximumChapters = 10_000

    private struct Document: Decodable {
        var chapters: [Chapter]
    }

    private struct Chapter: Decodable {
        var startTime: Double
        var title: String?
        var endTime: Double?
        var toc: Bool?
    }

    public static func parse(_ data: Data, duration: TimeInterval = 0) throws -> [MediaChapter] {
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
        guard let decoded = String(data: data, encoding: .utf8) else { throw Failure.invalidFormat }
        let text = decoded.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        guard !text.isEmpty else { throw Failure.empty }
        let chapters: [MediaChapter]
        if text.hasPrefix("{") {
            guard let document = try? JSONDecoder().decode(Document.self, from: Data(text.utf8)) else {
                throw Failure.invalidFormat
            }
            guard document.chapters.count <= maximumChapters else { throw Failure.tooLarge }
            chapters = try document.chapters.filter { $0.toc != false }.map { chapter in
                guard chapter.startTime.isFinite, chapter.startTime >= 0, chapter.startTime <= 31_536_000 else {
                    throw Failure.invalidTimeline
                }
                if let end = chapter.endTime, !end.isFinite || end > 31_536_000 || end <= chapter.startTime {
                    throw Failure.invalidTimeline
                }
                let title = chapter.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                return MediaChapter(startTime: chapter.startTime,
                                    title: title.flatMap { $0.isEmpty ? nil : $0 }
                                        ?? ChapterTimeFormatter.string(from: chapter.startTime), endTime: chapter.endTime)
            }
        } else if text.prefix(7).lowercased() == "chapter" {
            chapters = try numberedChapters(text)
        } else {
            chapters = try text.components(separatedBy: .newlines).compactMap { raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty { return nil }
                guard let split = line.firstIndex(where: { $0.isWhitespace }),
                      let time = timestamp(String(line[..<split])) else { throw Failure.invalidFormat }
                let title = line[split...].trimmingCharacters(in: .whitespaces)
                guard !title.isEmpty else { throw Failure.invalidFormat }
                return MediaChapter(startTime: time, title: title)
            }
        }
        guard !chapters.isEmpty else { throw Failure.empty }
        guard chapters.count <= maximumChapters else { throw Failure.tooLarge }
        var previous: TimeInterval = -1
        for (index, chapter) in chapters.enumerated() {
            guard chapter.startTime.isFinite, chapter.startTime >= 0, chapter.startTime <= 31_536_000, chapter.startTime > previous,
                  !(duration.isFinite && duration > 0 && chapter.startTime >= duration) else {
                throw Failure.invalidTimeline
            }
            guard chapter.title.count <= 500, !chapter.title.contains(where: { $0.isNewline }) else {
                throw Failure.invalidFormat
            }
            if let end = chapter.endTime {
                guard !(duration.isFinite && duration > 0 && end > duration),
                      !(index + 1 < chapters.count && end > chapters[index + 1].startTime) else {
                    throw Failure.invalidTimeline
                }
            }
            previous = chapter.startTime
        }
        return chapters
    }

    /// Matroska 简单章节格式按编号配对，名称行可以排在时间行前面。
    private static func numberedChapters(_ text: String) throws -> [MediaChapter] {
        struct Marker {
            var start: TimeInterval?
            var title: String?
        }
        var markers: [Int: Marker] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let equals = trimmed.firstIndex(of: "=") else { throw Failure.invalidFormat }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let name = key.hasSuffix("name")
            let digits = key.dropFirst(7).dropLast(name ? 4 : 0)
            guard key.hasPrefix("chapter"), digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(digits), number > 0 else { throw Failure.invalidFormat }
            var marker = markers[number] ?? Marker()
            if name {
                guard marker.title == nil else { throw Failure.invalidFormat }
                marker.title = value
            } else {
                guard marker.start == nil, let start = timestamp(value) else { throw Failure.invalidFormat }
                marker.start = start
            }
            markers[number] = marker
            guard markers.count <= maximumChapters else { throw Failure.tooLarge }
        }
        return try markers.sorted { $0.key < $1.key }.map { _, marker in
            guard let start = marker.start else { throw Failure.invalidFormat }
            guard start.isFinite, start <= 31_536_000 else { throw Failure.invalidTimeline }
            let title = marker.title.flatMap { $0.isEmpty ? nil : $0 } ?? ChapterTimeFormatter.string(from: start)
            return MediaChapter(startTime: start, title: title)
        }
    }

    private static func timestamp(_ value: String) -> TimeInterval? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              let secondsText = parts.last,
              secondsText.range(of: "^[0-9]{2}(\\.[0-9]+)?$", options: .regularExpression) != nil,
              let seconds = Double(secondsText), seconds < 60 else { return nil }
        let whole = parts.dropLast()
        guard whole.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              let first = Double(whole[0]), first.isFinite else { return nil }
        if parts.count == 2 { return first * 60 + seconds }
        guard let minutes = Double(whole[1]), minutes < 60 else { return nil }
        return first * 3_600 + minutes * 60 + seconds
    }
}

/// A preview remembers the record it was based on so a later cloud edit cannot be overwritten.
public struct SpokenChapterImportPreview: Sendable {
    public let songID: String
    public let chapters: [MediaChapter]
    public let previousRevision: String?

    public init(songID: String, data: Data, duration: TimeInterval, previousRevision: String?) throws {
        self.songID = songID
        self.chapters = try SpokenChapterImport.parse(data, duration: duration)
        self.previousRevision = previousRevision
    }

    public func record(replacing current: SpokenChapterRecord?) throws -> SpokenChapterRecord {
        guard current?.revision == previousRevision else { throw SpokenChapterGeneration.Failure.changedDuringGeneration }
        var record = SpokenChapterRecord(id: songID, chapters: chapters, transcriptFingerprint: "", providerName: "file")
        record.origin = .imported
        return record
    }
}
