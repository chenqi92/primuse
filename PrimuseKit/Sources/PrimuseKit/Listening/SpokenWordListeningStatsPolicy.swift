import Foundation

/// 播客与有声书收听统计摘要（本周 / 累计 / 静音跳过节省时间），供书架与播客页的统计条复用。
public struct SpokenWordListeningStatsSummary: Equatable, Sendable {
    public let weekSeconds: TimeInterval
    public let allTimeSeconds: TimeInterval
    public let silenceSkipSavedSeconds: TimeInterval

    public init(
        weekSeconds: TimeInterval,
        allTimeSeconds: TimeInterval,
        silenceSkipSavedSeconds: TimeInterval
    ) {
        self.weekSeconds = Self.sanitized(weekSeconds)
        self.allTimeSeconds = Self.sanitized(allTimeSeconds)
        self.silenceSkipSavedSeconds = Self.sanitized(silenceSkipSavedSeconds)
    }

    /// 避免刚装应用或误点几秒就展示全零统计条。
    public var hasAnyActivity: Bool {
        weekSeconds >= 60 || allTimeSeconds >= 60 || silenceSkipSavedSeconds >= 30
    }

    private static func sanitized(_ value: TimeInterval) -> TimeInterval {
        value.isFinite && value > 0 ? value : 0
    }
}

public enum SpokenWordListeningStatsPolicy {
    /// 统一的有声时长与节省时长格式化：>=1h 显示小时和分钟，>=1m 显示分钟，<1m 显示秒。
    public static func formattedDuration(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite && seconds > 0 ? Int64(seconds.rounded(.down)) : 0
        let style: Duration.UnitsFormatStyle
        if clamped >= 3_600 {
            style = .units(allowed: [.hours, .minutes], width: .abbreviated)
        } else if clamped >= 60 {
            style = .units(allowed: [.minutes], width: .abbreviated)
        } else {
            style = .units(allowed: [.seconds], width: .abbreviated, zeroValueUnits: .show(length: 1))
        }
        return Duration.seconds(clamped).formatted(style)
    }
}

/// 单文件有声书（如整本 M4B / MP3）详情页展示的一行章节状态。
public struct SpokenWordSingleFileChapterRow: Equatable, Sendable, Identifiable {
    public let index: Int
    public let chapter: MediaChapter
    public let duration: TimeInterval?
    public let isCompleted: Bool
    public let isCurrent: Bool
    public let progress: Double

    public var id: String { "\(index)-\(chapter.id)" }

    public init(
        index: Int,
        chapter: MediaChapter,
        duration: TimeInterval?,
        isCompleted: Bool,
        isCurrent: Bool,
        progress: Double
    ) {
        self.index = index
        self.chapter = chapter
        self.duration = duration
        self.isCompleted = isCompleted
        self.isCurrent = isCurrent
        self.progress = progress
    }
}

public enum SpokenWordSingleFileChapterPolicy {
    /// 由内嵌或生成章节列表结合总时长与播放进度，生成单文件书详情页的章节行模型。
    public static func rows(
        from chapters: [MediaChapter],
        totalDuration: TimeInterval,
        playbackPosition: TimeInterval?,
        isFinished: Bool
    ) -> [SpokenWordSingleFileChapterRow] {
        guard !chapters.isEmpty else { return [] }
        let safeTotal = totalDuration.isFinite && totalDuration > 0 ? totalDuration : 0
        let position: TimeInterval? = {
            guard let playbackPosition, playbackPosition.isFinite, playbackPosition >= 0 else { return nil }
            return playbackPosition
        }()
        let activeIndex: Int? = {
            guard !isFinished, let position else { return nil }
            return chapters.chapterIndex(at: position)
        }()

        return chapters.enumerated().map { index, chapter in
            let nextStart = index + 1 < chapters.count ? chapters[index + 1].startTime : nil
            let resolvedEnd: TimeInterval? = {
                if let end = chapter.endTime, end.isFinite, end > chapter.startTime {
                    return end
                }
                if let nextStart, nextStart.isFinite, nextStart > chapter.startTime {
                    return nextStart
                }
                if safeTotal > chapter.startTime {
                    return safeTotal
                }
                return nil
            }()
            let duration = resolvedEnd.map { max(0, $0 - chapter.startTime) }
            let isCurrent = activeIndex == index
            let isCompleted: Bool = {
                if isFinished { return true }
                guard let activeIndex else { return false }
                return index < activeIndex
            }()
            let progress: Double = {
                if isCompleted { return 1 }
                guard isCurrent, let position, let duration, duration > 0 else { return 0 }
                return min(1, max(0, (position - chapter.startTime) / duration))
            }()
            return SpokenWordSingleFileChapterRow(
                index: index,
                chapter: chapter,
                duration: duration,
                isCompleted: isCompleted,
                isCurrent: isCurrent,
                progress: progress
            )
        }
    }
}
