import Foundation

/// 展示屏要显示的全部文字信息。三端各自从自己的播放模型组装成这一份值。
struct ImmersiveStageTrack: Equatable {
    var title: String
    var artist: String
    var album: String
    /// "柳川 · 夜航 · Deluxe" —— 艺人与专辑合并成一行
    var subtitle: String
    /// "hi-res 96/24 flac" —— 已排好的规格串,展示时统一转大写并拉开字距
    var format: String
    var isPlaying: Bool
    /// 0...1
    var progress: Double
    var trackNumber: Int?
    var trackCount: Int?
    var elapsed: TimeInterval
    var duration: TimeInterval
    var source: String
    var nextTitle: String
    var queueSummary: String
    var genre: String
    var year: Int?
    /// 正在播的那首歌的 id，给「水彩小剧场」请求整首分析用；设置预览的演示曲目没有。
    var songID: String?

    var positionLabel: String {
        guard let trackNumber, trackNumber > 0 else {
            return String(localized: "immersive_now_playing")
        }
        if let trackCount,
           trackCount > 0,
           trackCount <= 99,
           trackNumber <= trackCount {
            return String(
                format: String(localized: "immersive_track_position_total_format"),
                trackNumber,
                trackCount
            )
        }
        return String(
            format: String(localized: "immersive_track_position_format"),
            trackNumber
        )
    }

    init(
        title: String,
        artist: String,
        album: String,
        format: String,
        isPlaying: Bool,
        progress: Double,
        trackNumber: Int? = nil,
        trackCount: Int? = nil,
        elapsed: TimeInterval = 0,
        duration: TimeInterval = 0,
        source: String = "",
        nextTitle: String = "",
        queueSummary: String = "",
        genre: String = "",
        year: Int? = nil,
        songID: String? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.format = format
        self.isPlaying = isPlaying
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.trackNumber = trackNumber
        self.trackCount = trackCount
        self.elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.source = source
        self.nextTitle = nextTitle
        self.queueSummary = queueSummary
        self.genre = genre
        self.year = year
        self.songID = songID
        // 缺哪个就不写哪个，免得只有专辑时开头挂一个「 · 」。
        subtitle = [artist, album == "—" ? "" : album]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
