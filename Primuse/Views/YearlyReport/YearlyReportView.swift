import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
typealias YearlyReportShareImage = UIImage
#elseif os(macOS)
import AppKit
typealias YearlyReportShareImage = NSImage
#endif

/// 听歌统计的章节，按讲述的先后排：听了多久 → 从哪首歌开始 → 听谁、听什么 → 口味 →
/// 什么时候听 → 高光 → 哪个月 → 从哪来 → 你是谁 → 谢幕。没有数据的章不出现。
enum YearlyChapterKind: String, Hashable, CaseIterable {
    case cover, firstSong, artists, songs, taste, time, moments, month, sources, personality, closing

    static func visible(in data: YearlyReportData) -> [YearlyChapterKind] {
        allCases.filter { $0.isAvailable(in: data) }
    }

    func isAvailable(in data: YearlyReportData) -> Bool {
        let recap = data.recap
        switch self {
        case .cover, .closing: return true
        case .firstSong: return data.highlights.firstPlay != nil
        case .artists: return !data.artists.isEmpty
        case .songs: return !data.songs.isEmpty
        case .taste, .personality: return data.personality != nil
        case .time: return recap.peakHour != nil
        case .moments:
            return YearlyReportFacts.hasSession(recap.longestSession)
                || (recap.longestStreak?.days ?? 0) >= YearlyReportFacts.minimumStreakDays
        case .month:
            // 只在一个月听过歌时没有可比的月份。
            guard data.scope.range == .all || data.scope.range == .year, let peak = data.highlights.peakMonth else { return false }
            return peak.plays < recap.totals.plays
        case .sources: return !data.sources.isEmpty
        }
    }

    func tone(in data: YearlyReportData) -> YearlyReportTone {
        switch self {
        case .cover: .cover
        case .firstSong: .firstSong
        case .artists: .artists
        case .songs: .songs
        case .taste: .taste
        case .time: .time(data.recap.peakDaypart ?? .evening)
        case .moments: .moments
        case .month: .month(data.highlights.peakMonth?.month ?? 1)
        case .sources: .sources
        case .personality: .personality
        case .closing: .closing
        }
    }
}

/// 几章共用的门槛。
enum YearlyReportFacts {
    /// 连听不到三首算不上「一口气」。
    static let minimumSessionSongs = 3
    static let minimumStreakDays = 3

    static func hasSession(_ session: ListeningRecap.Session?) -> Bool {
        guard let session else { return false }
        return session.songs >= minimumSessionSongs && session.seconds > 0
    }
}

/// 最近的状态始终只取本机近 30 天。
struct YearlyReportMood {
    let signals: ListeningMoodSignals
    /// 最近的播放时间，新的在前。
    let recentPlayDates: [Date]
    let clearedAt: Date?
}

/// 听歌统计按章节从上往下铺开。
///
/// 每章自己画一段从本章底色渐变到下一章底色的背景，整页连成一条色带；章与章之间
/// 一小段竖线接着。`header` 放在封面那一章最上面（换时间范围），`footer` 放在最后一章
/// 下面（清空记录），都落在同一条色带里。
struct YearlyReportPages<Header: View, Footer: View>: View {
    let data: YearlyReportData
    var mood: YearlyReportMood?
    /// 有声内容的时长只在高光里单独列出。
    var spokenWordSeconds: TimeInterval = 0
    @ViewBuilder let header: () -> Header
    @ViewBuilder let footer: () -> Footer

    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @State private var shareItem: ShareImageItem?

    var body: some View {
        let chapters = YearlyChapterKind.visible(in: data)
        VStack(spacing: 0) {
            ForEach(Array(chapters.enumerated()), id: \.element) { index, kind in
                section(kind, index: index, of: chapters)
            }
        }
        .tint(YearlyReportPalette.accent)
        .task {
            YearlyReportArtworkService.shared.ensureAvailable()
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: item.images)
        }
    }

    /// 底色：本章的颜色渐到下一章的颜色。首尾两章各自延伸到页面外（见 `YearlyReportBackdrop`）。
    static func edgeTones(of data: YearlyReportData) -> (top: YearlyReportTone, bottom: YearlyReportTone) {
        let chapters = YearlyChapterKind.visible(in: data)
        return (chapters.first?.tone(in: data) ?? .cover, chapters.last?.tone(in: data) ?? .closing)
    }

    private func section(_ kind: YearlyChapterKind, index: Int, of chapters: [YearlyChapterKind]) -> some View {
        let tone = kind.tone(in: data)
        let next = index + 1 < chapters.count ? chapters[index + 1].tone(in: data) : tone
        let isLast = index == chapters.count - 1
        return VStack(spacing: 0) {
            if index == 0 {
                header()
                    .padding(.bottom, 18)
            } else {
                YearlyThread()
                    .padding(.bottom, 22)
            }
            if kind == .closing, let mood, mood.signals.plays >= ListeningMoodRefreshPolicy.minimumPlays {
                ListeningMoodCard(
                    signals: mood.signals,
                    recentPlayDates: mood.recentPlayDates,
                    clearedAt: mood.clearedAt
                )
                .padding(.bottom, 30)
            }
            chapter(kind, number: index)
            if isLast {
                footer()
                    .padding(.top, 40)
            }
        }
        .padding(.horizontal, RecapStyle.horizontalPadding)
        .padding(.top, index == 0 ? 12 : 0)
        .padding(.bottom, isLast ? 56 : 30)
        .frame(maxWidth: RecapStyle.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [tone.color, next.color], startPoint: .top, endPoint: .bottom)
        }
        .id(kind)
    }

    @ViewBuilder
    private func chapter(_ kind: YearlyChapterKind, number: Int) -> some View {
        switch kind {
        case .cover: coverChapter
        case .firstSong: firstSongChapter(number)
        case .artists: artistsChapter(number)
        case .songs: songsChapter(number)
        case .taste: tasteChapter(number)
        case .time: timeChapter(number)
        case .moments: momentsChapter(number)
        case .month: monthChapter(number)
        case .sources: sourcesChapter(number)
        case .personality: personalityChapter(number)
        case .closing: closingChapter
        }
    }

    /// 「02 · 最常听的艺人」。
    private func eyebrow(_ number: Int, _ key: String.LocalizationValue) -> String {
        String(format: "%02d", number) + "  ·  " + String(localized: key)
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day())
    }

    private var shareTitle: String {
        switch data.scope.range {
        case .week, .month, .last7Days, .last30Days, .last90Days: coverLead ?? data.title
        case .year, .all: data.title
        }
    }

    // MARK: 封面

    private var coverChapter: some View {
        let totals = data.recap.totals
        return YearlyChapter(
            eyebrow: data.title,
            art: YearlyArt(name: "decor_overview_hourglass", fallbackSymbol: "hourglass", maxWidth: 200, maxHeight: 168),
            lead: [coverLead, growthLine].compactMap { $0 }
        ) {
            if totals.seconds > 0 {
                RecapHeroDuration(seconds: totals.seconds, numberSize: 56)
                    .multilineTextAlignment(.center)
            } else {
                YearlyHeadline(text: ListeningRankText.playCount(totals.plays))
            }
        } content: {
            YearlyFigureGrid(figures: coverFigures(totals))
        }
    }

    private func coverFigures(_ totals: ListeningRecap.Totals) -> [RecapFigureRow.Figure] {
        var figures: [RecapFigureRow.Figure] = [
            .init(id: "songs", value: totals.uniqueSongs.formatted(), label: String(localized: "stats_unique_songs")),
            .init(id: "artists", value: totals.uniqueArtists.formatted(), label: String(localized: "stats_recap_figure_artists")),
        ]
        if totals.seconds > 0 {
            figures.append(.init(id: "plays", value: totals.plays.formatted(), label: String(localized: "stats_total_plays")))
        } else if totals.uniqueAlbums > 0 {
            figures.append(.init(id: "albums", value: totals.uniqueAlbums.formatted(), label: String(localized: "stats_rank_albums")))
        }
        if totals.activeDays > 0 {
            figures.append(.init(id: "days", value: totals.activeDays.formatted(), label: String(localized: "stats_active_days")))
        }
        return figures
    }

    private var coverLead: String? {
        let start: Date
        if data.scope.range == .all {
            guard let first = data.highlights.firstPlay else { return nil }
            start = first.playedAt
        } else {
            start = data.interval.start
        }
        let end = data.isInProgress ? data.interval.end : data.interval.end.addingTimeInterval(-1)
        let first = dateLabel(start)
        let last = dateLabel(end)
        return first == last ? first : first + " – " + last
    }

    /// 今年还没过完就比去年同期，过完了比去年整年。
    private var growthLine: String? {
        guard data.scope.range == .year, let growth = data.growth else { return nil }
        let percent = Int((abs(growth) * 100).rounded())
        if growth > 0.05 {
            return String(format: String(localized: data.isInProgress ? "yearly_growth_more_so_far_format" : "yearly_card_growth_more_format"), percent)
        }
        if growth < -0.05 {
            return String(format: String(localized: data.isInProgress ? "yearly_growth_less_so_far_format" : "yearly_card_growth_less_format"), percent)
        }
        return String(localized: data.isInProgress ? "yearly_growth_same_so_far" : "yearly_card_growth_same")
    }

    // MARK: 第一首歌

    @ViewBuilder
    private func firstSongChapter(_ number: Int) -> some View {
        if let first = data.highlights.firstPlay {
            let when = first.playedAt.formatted(.dateTime.year().month().day().hour().minute())
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_first_song"),
                art: YearlyArt(name: "decor_first_song", fallbackSymbol: "play.rectangle.fill", maxWidth: 150, maxHeight: 190),
                lead: [first.artist.isEmpty ? when : first.artist + "  ·  " + when]
            ) {
                YearlyHeadline(text: first.title)
                    .opacity(isUnavailable(first) ? 0.5 : 1)
            }
        }
    }

    private func isUnavailable(_ play: ListeningYearHighlights.Play) -> Bool {
        guard let library, library.isReady else { return false }
        if let match = data.songs.first(where: { $0.artworkCandidateSongIDs.contains(play.songID) }) {
            return match.reportUnavailable(in: library)
        }
        return !PlayHistoryStore.shared.expandingResolvedSongIDs([play.songID])
            .contains { library.unobservedVisibleSong(id: $0)?.isPlayable == true }
    }

    // MARK: 最常听的艺人

    @ViewBuilder
    private func artistsChapter(_ number: Int) -> some View {
        if let leader = data.artists.first {
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_artists"),
                art: YearlyArt(name: "decor_trophy", fallbackSymbol: "trophy.fill", maxWidth: 180, maxHeight: 170),
                lead: [leader.totalSec > 0 ? String(
                    format: String(localized: "yearly_card_top_artist_detail_format"),
                    leader.playCount,
                    RecapHeroDuration.format(leader.totalSec)
                ) : ListeningRankText.playCount(leader.playCount)]
            ) {
                YearlyHeadline(text: leader.title)
                    .opacity(leader.reportUnavailable(in: library) ? 0.5 : 1)
            } content: {
                YearlyRankRows(
                    items: data.artists,
                    leaderPlayCount: leader.playCount,
                    firstPosition: 0,
                    isArtistRanking: true,
                    collapsedCount: 5
                )
            }
        }
    }

    // MARK: 最常听的歌曲

    @ViewBuilder
    private func songsChapter(_ number: Int) -> some View {
        if let leader = data.songs.first {
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_songs"),
                art: YearlyArt(name: "decor_record_stack", fallbackSymbol: "music.note.list", maxWidth: 140, maxHeight: 200),
                lead: [leader.subtitle.isEmpty
                    ? ListeningRankText.playCount(leader.playCount)
                    : String(format: String(localized: "yearly_meta_top_songs_sub_format"), leader.subtitle, leader.playCount)]
            ) {
                YearlyHeadline(text: leader.title)
                    .opacity(leader.reportUnavailable(in: library) ? 0.5 : 1)
            } content: {
                VStack(spacing: 16) {
                    YearlyRankRows(
                        items: data.songs,
                        leaderPlayCount: leader.playCount,
                        firstPosition: 0,
                        collapsedCount: 5
                    )
                    if data.albums.count > 1 {
                        YearlyAlbumShelf(
                            title: String(localized: "yearly_top_albums_title"),
                            items: Array(data.albums.prefix(8))
                        )
                    }
                }
            }
        }
    }

    // MARK: 口味

    @ViewBuilder
    private func tasteChapter(_ number: Int) -> some View {
        if let personality = data.personality {
            let recap = data.recap
            let explorer = personality.exploration == .explorer
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_taste"),
                art: YearlyArt(name: "decor_artists_chorus", fallbackSymbol: "person.3.fill", maxWidth: 300, maxHeight: 170),
                lead: [String(localized: explorer ? "yearly_taste_explorer_lead" : "yearly_taste_loyalist_lead")]
            ) {
                YearlyHeadline(text: String(localized: explorer ? "yearly_taste_explorer_title" : "yearly_taste_loyalist_title"))
            } content: {
                YearlyFactList(facts: tasteFacts(recap))
            }
        }
    }

    private func tasteFacts(_ recap: ListeningRecap) -> [YearlyFactList.Fact] {
        var facts = [YearlyFactList.Fact(
            symbol: "person.2.fill",
            text: String(
                format: String(localized: "yearly_taste_artists_format"),
                recap.totals.uniqueArtists,
                Int((recap.topFiveArtistShare * 100).rounded())
            )
        )]
        if recap.genreCount > 0, !recap.topGenres.isEmpty {
            facts.append(.init(symbol: "guitars.fill", text: String(
                format: String(localized: "yearly_taste_genres_format"),
                recap.genreCount,
                recap.topGenres.map(\.name).formatted(.list(type: .and))
            )))
        }
        if let discoveries = recap.discoveries, discoveries > 0 {
            facts.append(.init(symbol: "sparkles", text: String(
                format: String(localized: "yearly_discoveries_format"),
                discoveries
            )))
        }
        return facts
    }

    // MARK: 听歌的时间

    @ViewBuilder
    private func timeChapter(_ number: Int) -> some View {
        if let hour = data.recap.peakHour {
            let daypart = data.recap.peakDaypart ?? .of(hour: hour)
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_time"),
                art: YearlyArt(name: daypart.yearlyArtworkName, fallbackSymbol: daypart.symbolName, maxWidth: 340, maxHeight: 136),
                lead: [
                    String(format: String(localized: "yearly_card_time_detail_format"), daypart.localizedLabel),
                    String(format: String(localized: "yearly_time_night_share_format"), Int((data.recap.nightShare * 100).rounded())),
                ]
            ) {
                YearlyHeadline(text: hourLabel(hour))
            } content: {
                if let latest = data.highlights.latestNight {
                    YearlyFactList(facts: [.init(symbol: "moon.stars.fill", text: String(
                        format: String(localized: "yearly_latest_night_format"),
                        latest.title,
                        latest.playedAt.formatted(.dateTime.year().month().day().hour().minute())
                    ))])
                }
            }
        }
    }

    /// 「晚上11时」「11 PM」：按当前语言写钟点。
    private func hourLabel(_ hour: Int) -> String {
        let calendar = ListeningCalendar.current
        let date = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return date.formatted(.dateTime.hour())
    }

    // MARK: 高光时刻

    private func momentsChapter(_ number: Int) -> some View {
        let recap = data.recap
        let session = YearlyReportFacts.hasSession(recap.longestSession) ? recap.longestSession : nil
        let streak = recap.longestStreak.flatMap { $0.days >= YearlyReportFacts.minimumStreakDays ? $0 : nil }
        let facts = momentFacts(session: session, streak: streak)
        let headline: String
        let lead: String
        if let session {
            headline = RecapHeroDuration.format(session.seconds)
            lead = String(
                format: String(localized: "yearly_moments_session_lead_format"),
                dateLabel(session.start),
                session.songs
            )
        } else {
            headline = String(format: String(localized: "stats_moment_streak_format"), streak?.days ?? 0)
            lead = String(localized: "yearly_moments_streak_lead")
        }
        return YearlyChapter(
            eyebrow: eyebrow(number, "yearly_chapter_moments"),
            art: YearlyArt(name: "decor_badge_moment", fallbackSymbol: "rosette", maxWidth: 160, maxHeight: 150),
            lead: [lead]
        ) {
            YearlyHeadline(text: headline)
        } content: {
            if !facts.isEmpty {
                YearlyFactList(facts: facts)
            }
        }
    }

    /// 标题讲了最长的一次连听，这里补上连续天数、听得最多的一天和有声内容。
    private func momentFacts(session: ListeningRecap.Session?, streak: ListeningRecap.Streak?) -> [YearlyFactList.Fact] {
        let recap = data.recap
        var facts: [YearlyFactList.Fact] = []
        if session != nil, let streak {
            facts.append(.init(symbol: "flame.fill", text: String(format: String(localized: "stats_moment_streak_format"), streak.days)))
        }
        if recap.totals.activeDays > 1, let day = recap.busiestDay, day.seconds > 0 {
            facts.append(.init(symbol: "calendar", text: String(
                format: String(localized: "stats_moment_busiest_day_format"),
                dateLabel(day.date),
                RecapHeroDuration.format(day.seconds)
            )))
        }
        if spokenWordSeconds >= 60 {
            facts.append(.init(symbol: ListeningSpace.spokenWord.systemImage, text: String(
                format: String(localized: "stats_moment_spoken_format"),
                RecapHeroDuration.format(spokenWordSeconds)
            )))
        }
        return facts
    }

    // MARK: 音乐月

    @ViewBuilder
    private func monthChapter(_ number: Int) -> some View {
        if let peak = data.highlights.peakMonth {
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_month"),
                art: YearlyArt(name: String(format: "month_%02d", peak.month), fallbackSymbol: "calendar", maxWidth: 340, maxHeight: 164),
                lead: monthLead(peak)
            ) {
                YearlyHeadline(text: peak.start.formatted(.dateTime.year().month(.wide)))
            }
        }
    }

    private func monthLead(_ peak: ListeningYearHighlights.Month) -> [String] {
        var lead = [String(format: String(localized: "yearly_month_lead_format"), RecapHeroDuration.format(peak.seconds))]
        if let song = peak.topSong {
            lead.append(String(format: String(localized: "yearly_card_peak_month_top_format"), song.title))
        }
        return lead
    }

    // MARK: 音乐源

    @ViewBuilder
    private func sourcesChapter(_ number: Int) -> some View {
        let total = data.sources.reduce(0.0) { $0 + $1.seconds }
        // 一年里一秒时长都没记下来（只有次数）时：按播放次数排、按次数算占比，页面上不再说「时长」。
        let hasDuration = total > 0
        let sources: [YearlyReportData.SourceShare] = hasDuration ? data.sources : data.sources.sorted {
            $0.plays != $1.plays ? $0.plays > $1.plays : $0.sourceID < $1.sourceID
        }
        if let top = sources.first {
            let totalPlays = sources.reduce(0) { $0 + $1.plays }
            let percent: (YearlyReportData.SourceShare) -> Int = { share in
                if hasDuration { return Int((share.seconds / total * 100).rounded()) }
                return totalPlays > 0 ? Int((Double(share.plays) / Double(totalPlays) * 100).rounded()) : 0
            }
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_sources"),
                art: YearlyArt(name: "decor_sources_pipeline", fallbackSymbol: "point.3.connected.trianglepath.dotted", maxWidth: 300, maxHeight: 150),
                lead: hasDuration ? [String(format: String(localized: "yearly_sources_lead_format"), percent(top))] : []
            ) {
                YearlyHeadline(text: top.name)
                    .opacity(top.isDeleted ? 0.5 : 1)
            } content: {
                if sources.count > 1 {
                    VStack(spacing: 14) {
                        ForEach(sources.prefix(4)) { share in
                            YearlySourceRow(share: share, percent: percent(share), showsDurationShare: hasDuration)
                        }
                    }
                    .recapPanel(padding: 16)
                }
            }
        }
    }

    // MARK: 音乐人格

    @ViewBuilder
    private func personalityChapter(_ number: Int) -> some View {
        if let personality = data.personality {
            YearlyChapter(
                eyebrow: eyebrow(number, "yearly_chapter_personality"),
                art: YearlyArt(name: personality.assetName, fallbackSymbol: "person.crop.circle.fill", maxWidth: 230, maxHeight: 230),
                lead: personality.oneLiner.isEmpty ? [] : [personality.oneLiner]
            ) {
                YearlyHeadline(text: personality.displayName)
            } content: {
                VStack(spacing: 20) {
                    YearlyChipRow(labels: personality.traitLabels)
                    Button {
                        share(personality)
                    } label: {
                        Label("share", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(YearlyReportPalette.accent.opacity(0.12), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(YearlyReportPalette.accent)
                }
            }
        }
    }

    @MainActor
    private func share(_ personality: MusicPersonality) {
        let card = YearlyPersonalityShareCard(title: shareTitle, personality: personality)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        #if os(iOS)
        let image = renderer.uiImage
        #else
        let image = renderer.nsImage
        #endif
        if let image { shareItem = ShareImageItem(images: [image]) }
    }

    // MARK: 谢幕

    private var closingChapter: some View {
        YearlyChapter(
            eyebrow: String(localized: data.isInProgress ? "yearly_chapter_to_be_continued" : "yearly_chapter_closing"),
            art: YearlyArt(name: "decor_curtain_close", fallbackSymbol: "music.note", maxWidth: 340, maxHeight: 180),
            lead: []
        ) {
            YearlyHeadline(text: String(localized: "yearly_card_closing_thanks"), style: .title2)
        }
    }
}

extension YearlyReportPages where Header == EmptyView, Footer == EmptyView {
    init(data: YearlyReportData, mood: YearlyReportMood? = nil, spokenWordSeconds: TimeInterval = 0) {
        self.init(data: data, mood: mood, spokenWordSeconds: spokenWordSeconds, header: { EmptyView() }, footer: { EmptyView() })
    }
}

/// 页面上下拉过头时露出的底色：上半是第一章的颜色，下半是最后一章的颜色。
struct YearlyReportBackdrop: View {
    let top: YearlyReportTone
    let bottom: YearlyReportTone

    var body: some View {
        VStack(spacing: 0) {
            top.color
            bottom.color
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

// MARK: - 分享图

/// 音乐人格分享卡的显式深色常量，避免 macOS 浅色模式下 `ImageRenderer` 将动态 `NSColor`
/// 解析成浅色底而导致白字对比度失效。
enum YearlyPersonalityShareCardStyle {
    static let backgroundTop = Color(.sRGB, red: 40.0 / 255.0, green: 22.0 / 255.0, blue: 58.0 / 255.0, opacity: 1)
    static let backgroundBottom = Color(.sRGB, red: 46.0 / 255.0, green: 20.0 / 255.0, blue: 30.0 / 255.0, opacity: 1)
    static let accent = Color(.sRGB, red: 246.0 / 255.0, green: 168.0 / 255.0, blue: 86.0 / 255.0, opacity: 1)
}

/// 音乐人格的分享图：固定深色，竖版 360 × 640 点，按 3 倍渲染成 1080 × 1920。
struct YearlyPersonalityShareCard: View {
    let title: String
    let personality: MusicPersonality

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: title)
                .font(.system(size: 13, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(YearlyPersonalityShareCardStyle.accent)
                .padding(.top, 54)
            Spacer(minLength: 12)
            YearlyArtView(art: YearlyArt(
                name: personality.assetName,
                fallbackSymbol: "person.crop.circle.fill",
                maxWidth: 260,
                maxHeight: 260
            ))
            Text(verbatim: String(localized: "yearly_chapter_personality"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.top, 24)
            Text(verbatim: personality.displayName)
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            Text(verbatim: personality.oneLiner)
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 12)
            YearlyChipRow(labels: personality.traitLabels)
                .padding(.top, 18)
            Spacer(minLength: 12)
            Text(verbatim: String(localized: "yearly_share_footer"))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .padding(.bottom, 28)
        }
        .padding(.horizontal, 32)
        .frame(width: 360, height: 640)
        .tint(YearlyPersonalityShareCardStyle.accent)
        .background {
            LinearGradient(
                colors: [
                    YearlyPersonalityShareCardStyle.backgroundTop,
                    YearlyPersonalityShareCardStyle.backgroundBottom,
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

private struct ShareImageItem: Identifiable {
    let id = UUID()
    let images: [YearlyReportShareImage]
}

// MARK: - 叫法

extension MusicPersonality {
    /// 四个维度的标签：爱探索 / 杂食 / 追新 / 夜行……
    var traitLabels: [String] {
        [
            exploration == .explorer ? "stats_trait_explorer" : "stats_trait_loyalist",
            diversity == .omnivore ? "stats_trait_omnivore" : "stats_trait_focused",
            recency == .new ? "stats_trait_new" : "stats_trait_vintage",
            dayCycle == .day ? "stats_trait_day" : "stats_trait_moon",
        ].map { String(localized: String.LocalizationValue($0)) }
    }
}

extension ListeningDaypart {
    var symbolName: String {
        switch self {
        case .dawn: "sunrise.fill"
        case .morning: "sun.max.fill"
        case .afternoon: "sun.haze.fill"
        case .evening: "sunset.fill"
        case .lateNight: "moon.stars.fill"
        }
    }

    /// 时段插画：清晨、白天、傍晚、深夜四张。
    var yearlyArtworkName: String {
        switch self {
        case .dawn: "timeofday_dawn"
        case .morning, .afternoon: "timeofday_noon"
        case .evening: "timeofday_dusk"
        case .lateNight: "timeofday_night"
        }
    }
}
