import Foundation

/// 某一有声空间从播放历史聚合出的本周与历史累计收听时长，
/// 与「缩短停顿已节省时间」解耦缓存，避免播放时钟每拍重扫历史。
public struct SpokenWordListeningTotals: Equatable, Sendable {
    public let weekSeconds: TimeInterval
    public let allTimeSeconds: TimeInterval

    public static let zero = Self(weekSeconds: 0, allTimeSeconds: 0)

    public init(weekSeconds: TimeInterval, allTimeSeconds: TimeInterval) {
        self.weekSeconds = weekSeconds.isFinite && weekSeconds > 0 ? weekSeconds : 0
        self.allTimeSeconds = allTimeSeconds.isFinite && allTimeSeconds > 0 ? allTimeSeconds : 0
    }

    public var hasListeningActivity: Bool {
        weekSeconds >= SpokenWordListeningStatsSummary.minimumListeningSeconds
            || allTimeSeconds >= SpokenWordListeningStatsSummary.minimumListeningSeconds
    }
}

/// 播客与有声书收听统计摘要（本周 / 累计 / 静音跳过节省时间），供书架与播客页的统计条复用。
public struct SpokenWordListeningStatsSummary: Equatable, Sendable {
    public static let minimumListeningSeconds: TimeInterval = 60
    public static let minimumSavingsSeconds: TimeInterval = 30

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
        weekSeconds >= Self.minimumListeningSeconds
            || allTimeSeconds >= Self.minimumListeningSeconds
            || silenceSkipSavedSeconds >= Self.minimumSavingsSeconds
    }

    private static func sanitized(_ value: TimeInterval) -> TimeInterval {
        value.isFinite && value > 0 ? value : 0
    }
}

public enum SpokenWordListeningStatsPolicy {
    /// 统一的有声时长与节省时长格式化：>=1h 显示小时和分钟，>=1m 显示分钟，<1m 显示秒。
    public static func formattedDuration(_ seconds: TimeInterval) -> String {
        let clamped = seconds > 0 ? Int64(exactly: seconds.rounded(.down)) ?? 0 : 0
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
    /// 计算单章内进度（0...1），供独立的当前章进度条小视图单独订阅播放时间时调用。
    public static func chapterProgress(
        position: TimeInterval?,
        chapterStart: TimeInterval,
        chapterDuration: TimeInterval?
    ) -> Double {
        guard let position, position.isFinite, position >= chapterStart,
              let chapterDuration, chapterDuration.isFinite, chapterDuration > 0 else { return 0 }
        return min(1, max(0, (position - chapterStart) / chapterDuration))
    }

    /// 仅按当前章节下标生成章节行，不读取实时播放秒数，避免详情页随播放时钟每拍整页重建。
    public static func rows(
        from chapters: [MediaChapter],
        totalDuration: TimeInterval,
        activeChapterIndex: Int?,
        isFinished: Bool
    ) -> [SpokenWordSingleFileChapterRow] {
        buildRows(
            from: chapters,
            totalDuration: totalDuration,
            activeIndex: isFinished ? nil : activeChapterIndex,
            position: nil,
            isFinished: isFinished
        )
    }

    /// 由内嵌或生成章节列表结合总时长与播放进度，生成单文件书详情页的章节行模型。
    public static func rows(
        from chapters: [MediaChapter],
        totalDuration: TimeInterval,
        playbackPosition: TimeInterval?,
        isFinished: Bool
    ) -> [SpokenWordSingleFileChapterRow] {
        let position: TimeInterval? = {
            guard let playbackPosition, playbackPosition.isFinite, playbackPosition >= 0 else { return nil }
            return playbackPosition
        }()
        let activeIndex: Int? = {
            guard !isFinished, let position else { return nil }
            return chapters.chapterIndex(at: position)
        }()
        return buildRows(
            from: chapters,
            totalDuration: totalDuration,
            activeIndex: activeIndex,
            position: position,
            isFinished: isFinished
        )
    }

    private static func buildRows(
        from chapters: [MediaChapter],
        totalDuration: TimeInterval,
        activeIndex: Int?,
        position: TimeInterval?,
        isFinished: Bool
    ) -> [SpokenWordSingleFileChapterRow] {
        guard !chapters.isEmpty else { return [] }
        let safeTotal = totalDuration.isFinite && totalDuration > 0 ? totalDuration : 0

        return chapters.enumerated().map { index, original in
            // 没写名字的标记按第几个来叫,和播放页的目录、锁屏上的一样。
            let chapter = SpokenWordNaming.mark(at: index, in: chapters) ?? original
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
                guard isCurrent else { return 0 }
                return chapterProgress(position: position, chapterStart: chapter.startTime, chapterDuration: duration)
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
