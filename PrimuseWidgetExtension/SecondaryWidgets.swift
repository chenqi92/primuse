import SwiftUI
import WidgetKit
import PrimuseKit

// The four "secondary" home-screen widgets — lyrics, listening stats, music
// sources and year-in-review. Each reads its own App Group snapshot (written by
// the main app) and falls back to demo content for the system gallery preview.
// Styling reuses WidgetDesign so they sit consistently next to the shipping
// Now Playing / Recently Played widgets.

private func reloadPolicy(continuationDate: Date? = nil) -> TimelineReloadPolicy {
    let next = [WidgetSettings.nextRefreshDate(), continuationDate]
        .compactMap { $0 }
        .min()
    if let next {
        return .after(next)
    }
    return .never
}

// MARK: - Lyrics

private extension LyricsSnapshot {
    /// Copy with a recomputed current-line index — lets the widget timeline
    /// advance the highlight without re-reading the App Group.
    func with(anchorIndex newIndex: Int) -> LyricsSnapshot {
        var copy = self
        copy.anchorIndex = newIndex
        return copy
    }
}

struct LyricsEntry: TimelineEntry {
    let date: Date
    let snapshot: LyricsSnapshot?
}

struct LyricsTimelineBatch {
    let entries: [LyricsEntry]
    /// WidgetKit asks for the next bounded batch at this lyric transition.
    let nextReloadDate: Date?
}

struct LyricsProvider: TimelineProvider {
    func placeholder(in context: Context) -> LyricsEntry {
        LyricsEntry(date: Date(), snapshot: Self.demo)
    }

    func getSnapshot(in context: Context, completion: @escaping (LyricsEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        let now = Date()
        let snap = Self.snapshotAlignedWithPlayback(LyricsSnapshot.load(), playback: PlaybackState.load())
        let entry = snap.flatMap { Self.timelineBatch(for: $0, from: now, maximumFutureEntries: 0).entries.first }
        completion(entry ?? LyricsEntry(date: now, snapshot: nil))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LyricsEntry>) -> Void) {
        let now = Date()
        let playback = PlaybackState.load()
        let loaded = Self.snapshotAlignedWithPlayback(
            LyricsSnapshot.load(),
            playback: playback
        )
        Self.requestLyricsIfMissing(playback: playback, snapshot: loaded)
        WidgetRenderReceipt.record(
            kind: "Lyrics.\(context.family)",
            songID: loaded?.songID,
            coverImageName: loaded?.coverImageName
        )
        guard let snap = loaded, !snap.lines.isEmpty else {
            completion(Timeline(entries: [LyricsEntry(date: now, snapshot: loaded)], policy: reloadPolicy()))
            return
        }

        // Project forward from the playback position captured at `updatedAt`.
        // We emit one entry per upcoming line so WidgetKit advances the
        // highlight on cue without polling the main app.
        let batch = Self.timelineBatch(for: snap, from: now)
        completion(Timeline(
            entries: batch.entries,
            policy: reloadPolicy(continuationDate: batch.nextReloadDate)
        ))
    }

    /// 设置里允许把歌词交给小组件。
    static var sharesLyrics: Bool {
        WidgetSettings.syncEnabled()
            && WidgetSettings.widgetEnabled(PrimuseConstants.widgetLyricsEnabledKey)
            && WidgetSettings.sharedDataScope().includesLyrics
    }

    /// 刚放到桌面上、App 正在后台播放时,App 还不知道有这个小组件、不发布歌词:叫它一声
    /// (`WidgetLyricsDemandSignal`),不用等到下一首。
    static func requestLyricsIfMissing(playback: PlaybackState?, snapshot: LyricsSnapshot?) {
        guard sharesLyrics,
              WidgetLyricsDemandSignal.shouldRequest(playback: playback, snapshot: snapshot) else { return }
        WidgetLyricsDemandSignal.post()
    }

    /// Playback state is refreshed on every discrete play/pause/seek event,
    /// while macOS may keep the same lyric payload for the whole song. Project
    /// that newer sample into the lyric snapshot so both standalone and large
    /// Now Playing widgets follow seeks without reloading lyric text.
    static func snapshotAlignedWithPlayback(
        _ snapshot: LyricsSnapshot?,
        playback: PlaybackState?
    ) -> LyricsSnapshot? {
        guard sharesLyrics else { return nil }
        return WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(
            snapshot,
            playback: playback
        )
    }

    /// Builds entries whose `anchorIndex` advances as playback progresses,
    /// computed purely from the saved line timings + `updatedAt`. Paused
    /// snapshots yield a single static entry.
    static func timelineBatch(
        for snap: LyricsSnapshot,
        from now: Date,
        maximumFutureEntries: Int = WidgetLyricsPresentationPolicy.timelineCapacity
    ) -> LyricsTimelineBatch {
        let timeline = WidgetLyricsPresentationPolicy.timeline(for: snap, from: now, maximumFutureEntries: maximumFutureEntries)
        return LyricsTimelineBatch(
            entries: timeline.entries.map { LyricsEntry(date: $0.date, snapshot: snap.with(anchorIndex: $0.index)) },
            nextReloadDate: timeline.nextReloadDate
        )
    }

    static let demo = LyricsSnapshot(
        songID: "demo", title: PMString("ext.widget.demo.songTitle"), artist: PMString("ext.widget.demo.track"), coverImageName: nil,
        lines: [
            WidgetLyricLine(time: 0, text: PMString("ext.widget.demo.lyric1")),
            WidgetLyricLine(time: 3, text: PMString("ext.widget.demo.lyric2")),
            WidgetLyricLine(time: 6, text: PMString("ext.widget.demo.lyric3")),
            WidgetLyricLine(time: 9, text: PMString("ext.widget.demo.lyric4")),
        ],
        anchorIndex: 1, isPlaying: true
    )
}

struct LyricsWidget: Widget {
    let kind = "LyricsWidget"

    #if os(iOS)
    private var disfavoredLocations: [WidgetLocation] {
        if #available(iOS 26.0, *) { return [.carPlay] }
        return []
    }
    #endif

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LyricsProvider()) { entry in
            LyricsWidgetView(entry: entry)
        }
        .contentMarginsDisabled()
        .configurationDisplayName(PMString("ext.widget.lyrics.displayName"))
        .description(PMString("ext.widget.lyrics.description"))
        #if os(iOS)
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .disfavoredLocations(disfavoredLocations, for: [.systemSmall])
        #else
        .supportedFamilies([.systemMedium, .systemLarge])
        #endif
    }
}

struct LyricsWidgetView: View {
    let entry: LyricsEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snap = entry.snapshot, !snap.lines.isEmpty {
            content(snap)
        } else {
            WidgetEmptyState(symbol: "quote.bubble", title: PMString("ext.widget.lyrics.empty.title"),
                             subtitle: PMString("ext.widget.lyrics.empty.subtitle"))
        }
    }

    @ViewBuilder private func content(_ snap: LyricsSnapshot) -> some View {
        if family == .systemSmall {
            WidgetCanvas(padding: 14, showsContours: false) {
                VStack(spacing: 6) {
                    if snap.lines.indices.contains(snap.anchorIndex) {
                        Text(verbatim: snap.title)
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                        VStack(spacing: 4) {
                            Text(verbatim: snap.lines[snap.anchorIndex].text)
                                .font(.headline.bold()).foregroundStyle(.primary)
                                .lineLimit(4).minimumScaleFactor(0.85).layoutPriority(1)
                            let next = snap.anchorIndex + 1
                            if snap.lines.indices.contains(next) {
                                Text(verbatim: snap.lines[next].text)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .modifier(WidgetLyricHandoff(key: snap.anchorIndex))
                        .modifier(WidgetLyricsDirectionModifier(direction: WidgetLyricsPresentationPolicy.writingDirection(
                            for: snap.lines, preferredDirection: snap.writingDirection
                        )))
                    } else {
                        Text(verbatim: snap.title).font(.headline.bold()).lineLimit(3)
                        Text(verbatim: snap.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if family == .systemLarge {
            WidgetCanvas(padding: 16, showsContours: false, coverImageName: snap.coverImageName, tint: WidgetDesign.brandTint) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        WidgetCoverImageView(coverImageName: snap.coverImageName, cornerRadius: 8, maxPixelSize: 160)
                            .frame(width: 36, height: 36)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: snap.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(WidgetDesign.strongText)
                                .lineLimit(1)
                            if !snap.artist.isEmpty {
                                Text(verbatim: snap.artist)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(WidgetDesign.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Rectangle()
                        .fill(WidgetDesign.hairline)
                        .frame(height: 1)
                        .accessibilityHidden(true)
                    AdaptiveWidgetLyricsView(lines: snap.lines, anchorIndex: snap.anchorIndex,
                                             preferredDirection: snap.writingDirection, typography: .standaloneLarge,
                                             songID: snap.songID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        } else {
            WidgetCanvas(padding: 0, showsContours: false, coverImageName: snap.coverImageName, tint: WidgetDesign.brandTint) {
                GeometryReader { geometry in
                    let coverWidth = geometry.size.width * 0.40
                    HStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 9) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(snap.title).font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.primary).lineLimit(1)
                                Text(snap.artist).font(.system(size: 10))
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                            AdaptiveWidgetLyricsView(lines: snap.lines, anchorIndex: snap.anchorIndex,
                                                     preferredDirection: snap.writingDirection, typography: .standalone,
                                                     songID: snap.songID)
                        }
                        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 14)
                        .frame(width: geometry.size.width - coverWidth, height: geometry.size.height)
                        WidgetCoverImageView(coverImageName: snap.coverImageName, cornerRadius: 0)
                            .frame(width: coverWidth, height: geometry.size.height).clipped()
                            .mask {
                                LinearGradient(stops: [.init(color: .clear, location: 0),
                                                       .init(color: .black, location: 0.20)],
                                               startPoint: .leading, endPoint: .trailing)
                            }
                            .accessibilityHidden(true)
                    }
                    .widgetBounds(geometry.size)
                }
            }
        }
    }
}

struct WidgetLyricHandoff<Key: Hashable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let key: Key

    func body(content: Content) -> some View {
        ZStack {
            content.id(key)
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity.combined(with: .offset(y: 6)),
                    removal: .opacity.combined(with: .offset(y: -6))
                ))
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: key)
        .clipped()
    }
}

enum WidgetLyricsTypography: Equatable {
    case standalone
    case standaloneLarge
    case compact
}

/// Fits the richest lyric context the widget's remaining height can hold. The
/// current row is measured without truncation first, so surrounding rows are
/// dropped before the lyric itself is shortened.
struct AdaptiveWidgetLyricsView: View {
    let lines: [WidgetLyricLine]
    let anchorIndex: Int
    let preferredDirection: LyricWritingDirection?
    let typography: WidgetLyricsTypography
    var songID: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .headline) private var largeCurrentSize: CGFloat = 17.5
    @ScaledMetric(relativeTo: .subheadline) private var largeAdjacentSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .headline) private var standaloneCurrentSize: CGFloat = 18
    @ScaledMetric(relativeTo: .subheadline) private var standaloneAdjacentSize: CGFloat = 13
    @ScaledMetric(relativeTo: .subheadline) private var compactCurrentSize: CGFloat = 12.5
    @ScaledMetric(relativeTo: .caption) private var compactAdjacentSize: CGFloat = 11.5

    init(
        lines: [WidgetLyricLine],
        anchorIndex: Int,
        preferredDirection: LyricWritingDirection?,
        typography: WidgetLyricsTypography,
        songID: String? = nil
    ) {
        self.lines = lines
        self.anchorIndex = anchorIndex
        self.preferredDirection = preferredDirection
        self.typography = typography
        self.songID = songID
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if typography == .standaloneLarge {
                    ViewThatFits(in: .vertical) { // crash-pattern: allow viewthatfits-foreach 小组件由 WidgetKit 按快照一次排版,没有异步 DisplayLink 测量
                        lyricRows(maximumRowCount: 8, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 7, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 6, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 5, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 4, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 3, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 2, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 1, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(
                            maximumRowCount: 1,
                            currentLineLimit: max(1, min(6, Int(geometry.size.height / (currentFontSize * 1.25)))),
                            adjacentLineLimit: 1,
                            currentMinimumScaleFactor: 0.78
                        )
                        .frame(width: geometry.size.width)
                    }
                } else {
                    ViewThatFits(in: .vertical) { // crash-pattern: allow viewthatfits-foreach 小组件由 WidgetKit 按快照一次排版,没有异步 DisplayLink 测量
                        lyricRows(
                            maximumRowCount: WidgetLyricsPresentationPolicy.compactMaximumRowCount,
                            currentLineLimit: nil,
                            adjacentLineLimit: 1
                        )
                        .frame(width: geometry.size.width)
                        lyricRows(maximumRowCount: 2, currentLineLimit: nil, adjacentLineLimit: 1)
                            .frame(width: geometry.size.width)
                        lyricRows(
                            maximumRowCount: 1,
                            currentLineLimit: nil,
                            adjacentLineLimit: 1
                        )
                        .frame(width: geometry.size.width)
                        lyricRows(
                            maximumRowCount: 1,
                            currentLineLimit: max(1, min(typography == .compact ? 3 : 5,
                                                       Int(geometry.size.height / (currentFontSize * 1.25)))),
                            adjacentLineLimit: 1,
                            currentMinimumScaleFactor: 0.78
                        )
                        .frame(width: geometry.size.width)
                    }
                }
            }
            .id(songID ?? "")
            .frame(
                width: geometry.size.width,
                height: geometry.size.height
            )
            .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: anchorIndex)
            .clipped()
            .modifier(WidgetLyricsDirectionModifier(direction: writingDirection))
        }
    }

    private var writingDirection: LyricWritingDirection {
        WidgetLyricsPresentationPolicy.writingDirection(
            for: lines,
            preferredDirection: preferredDirection
        )
    }

    private var currentFontSize: CGFloat {
        switch typography {
        case .standaloneLarge: largeCurrentSize
        case .standalone: standaloneCurrentSize
        case .compact: compactCurrentSize
        }
    }

    private var adjacentFontSize: CGFloat {
        switch typography {
        case .standaloneLarge: largeAdjacentSize
        case .standalone: standaloneAdjacentSize
        case .compact: compactAdjacentSize
        }
    }

    private var rowSpacing: CGFloat {
        switch typography {
        case .compact: 3
        case .standaloneLarge: 6
        case .standalone: 5
        }
    }

    private var currentColor: Color {
        typography == .compact ? WidgetDesign.strongText : WidgetDesign.brandTint
    }

    private func rowWeight(for role: WidgetLyricPresentationRole) -> Font.Weight {
        switch role {
        case .current:
            .bold
        case .previous:
            typography == .standaloneLarge ? .regular : .medium
        case .next:
            .medium
        }
    }

    private func rowColor(for role: WidgetLyricPresentationRole) -> Color {
        switch role {
        case .current:
            currentColor
        case .previous:
            typography == .standaloneLarge ? WidgetDesign.tertiaryText.opacity(0.68) : WidgetDesign.tertiaryText
        case .next:
            typography == .standaloneLarge ? WidgetDesign.secondaryText : WidgetDesign.tertiaryText
        }
    }

    private func lyricRows(
        maximumRowCount: Int,
        currentLineLimit: Int?,
        adjacentLineLimit: Int?,
        currentMinimumScaleFactor: CGFloat = 1
    ) -> some View {
        let rows = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: anchorIndex,
            maximumRowCount: maximumRowCount
        )

        return VStack(spacing: rowSpacing) {
            ForEach(rows) { row in
                let isCurrent = row.role == .current
                Text(verbatim: row.text)
                    .font(.system(
                        size: isCurrent ? currentFontSize : adjacentFontSize,
                        weight: rowWeight(for: row.role)
                    ))
                    .foregroundStyle(rowColor(for: row.role))
                    .multilineTextAlignment(.center)
                    .lineLimit(isCurrent ? currentLineLimit : adjacentLineLimit)
                    .minimumScaleFactor(isCurrent ? currentMinimumScaleFactor : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, isCurrent && typography == .standaloneLarge ? 1.5 : 0)
                    .frame(maxWidth: .infinity)
                    .layoutPriority(isCurrent ? 2 : 1)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 10)),
                        removal: .opacity.combined(with: .offset(y: -10))
                    ))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct WidgetLyricsDirectionModifier: ViewModifier {
    @Environment(\.layoutDirection) private var inheritedDirection

    let direction: LyricWritingDirection

    func body(content: Content) -> some View {
        content.environment(\.layoutDirection, effectiveDirection)
    }

    private var effectiveDirection: LayoutDirection {
        switch direction {
        case .rightToLeft:
            return .rightToLeft
        case .leftToRight:
            return .leftToRight
        case .natural:
            return inheritedDirection
        }
    }
}

// MARK: - Listening stats

struct StatsEntry: TimelineEntry {
    let date: Date
    let snapshot: ListeningStatsSnapshot?
}

struct StatsProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatsEntry {
        StatsEntry(date: Date(), snapshot: Self.demo)
    }

    func getSnapshot(in context: Context, completion: @escaping (StatsEntry) -> Void) {
        let snap = context.isPreview ? Self.demo : ListeningStatsSnapshot.load()
        completion(StatsEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatsEntry>) -> Void) {
        let entry = StatsEntry(date: Date(), snapshot: ListeningStatsSnapshot.load())
        completion(Timeline(entries: [entry], policy: reloadPolicy()))
    }

    static let demo = ListeningStatsSnapshot(
        totalPlays: 246, totalSeconds: 17 * 3600,
        dailyCounts: [1, 0, 4, 2, 8, 12, 5, 0, 3, 6, 9, 1, 0, 4, 7, 5, 10, 12, 3, 6, 4, 0, 8, 11, 2, 5, 9, 1, 4, 6],
        topSongTitle: PMString("ext.widget.demo.topSong"),
        topSongArtist: PMString("ext.widget.demo.topArtist")
    )
}

struct ListeningStatsWidget: Widget {
    let kind = "ListeningStatsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StatsProvider()) { entry in
            StatsWidgetView(entry: entry)
        }
        .contentMarginsDisabled()
        .configurationDisplayName(PMString("ext.widget.stats.displayName"))
        .description(PMString("ext.widget.stats.description"))
        .supportedFamilies([.systemMedium])
    }
}

struct StatsWidgetView: View {
    let entry: StatsEntry

    var body: some View {
        let snap = entry.snapshot ?? ListeningStatsSnapshot(totalPlays: 0, totalSeconds: 0,
                                                            dailyCounts: [], topSongTitle: nil, topSongArtist: nil)
        let tint = WidgetDesign.brandTint
        let counts = Array(snap.dailyCounts.prefix(31))
        return WidgetCanvas(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    WidgetSectionEyebrow(text: PMString("ext.widget.stats.eyebrow"))
                    Spacer()
                    Text(snap.updatedAt, format: .dateTime.year().month(.wide))
                        .font(.system(size: 9.5))
                        .foregroundStyle(WidgetDesign.tertiaryText)
                }
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(snap.totalPlays)")
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .foregroundStyle(tint)
                        Text(PMString("ext.widget.stats.plays"))
                            .font(.system(size: 10))
                            .foregroundStyle(WidgetDesign.tertiaryText)
                        Text(PMString("ext.widget.stats.hoursFormat", snap.totalHours))
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(WidgetDesign.strongText)
                            .padding(.top, 8)
                        Text(PMString("ext.widget.stats.totalTime"))
                            .font(.system(size: 10))
                            .foregroundStyle(WidgetDesign.tertiaryText)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(9), spacing: 3), count: counts.count == 31 ? 16 : 15), spacing: 3) {
                            ForEach(Array(counts.enumerated()), id: \.offset) { _, value in
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(value == 0 ? Color.primary.opacity(0.10)
                                          : tint.opacity(0.30 + min(Double(value), 12) * 0.05))
                                    .frame(width: 9, height: 9)
                            }
                        }
                        if let title = snap.topSongTitle {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(PMString("ext.widget.stats.topThisMonth"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(WidgetDesign.secondaryText)
                                Text("\(title)\(snap.topSongArtist.map { " · \($0)" } ?? "")")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(WidgetDesign.tertiaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - Music sources

struct SourcesEntry: TimelineEntry {
    let date: Date
    let snapshot: SourcesSnapshot?
}

struct SourcesProvider: TimelineProvider {
    func placeholder(in context: Context) -> SourcesEntry {
        SourcesEntry(date: Date(), snapshot: Self.demo)
    }

    func getSnapshot(in context: Context, completion: @escaping (SourcesEntry) -> Void) {
        let snap = context.isPreview ? Self.demo : SourcesSnapshot.load()
        completion(SourcesEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SourcesEntry>) -> Void) {
        let entry = SourcesEntry(date: Date(), snapshot: SourcesSnapshot.load())
        completion(Timeline(entries: [entry], policy: reloadPolicy()))
    }

    static let demo = SourcesSnapshot(
        totalIndexed: 10737,
        sources: [
            WidgetSourceEntry(id: "1", name: PMString("src.displayName.baiduPan"), iconName: "externaldrive.connected.to.line.below", songCount: 4200, status: .online),
            WidgetSourceEntry(id: "2", name: "Apple Music", iconName: "music.note", songCount: 1800, status: .online),
            WidgetSourceEntry(id: "3", name: "Navidrome", iconName: "server.rack", songCount: 3100, status: .scanning),
            WidgetSourceEntry(id: "4", name: "Synology", iconName: "externaldrive", songCount: 1637, status: .online),
        ]
    )
}

struct MusicSourcesWidget: Widget {
    let kind = "MusicSourcesWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SourcesProvider()) { entry in
            SourcesWidgetView(entry: entry)
        }
        .contentMarginsDisabled()
        .configurationDisplayName(PMString("ext.widget.sources.displayName"))
        .description(PMString("ext.widget.sources.description"))
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct SourcesWidgetView: View {
    let entry: SourcesEntry
    @Environment(\.widgetFamily) private var family

    private func statusColor(_ status: WidgetSourceStatus) -> Color {
        switch status {
        case .online:    return WidgetDesign.fern
        case .scanning:  return WidgetDesign.amber
        case .attention: return WidgetDesign.rose
        case .disabled:  return WidgetDesign.tertiaryText
        }
    }

    var body: some View {
        let snap = entry.snapshot ?? SourcesSnapshot(totalIndexed: 0, sources: [])
        let shown = Array(snap.sources.prefix(family == .systemSmall ? 4 : 6))
        return WidgetCanvas(padding: 14) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    WidgetSectionEyebrow(text: PMString("ext.widget.sources.eyebrow"))
                    Spacer()
                    Text("\(snap.sourceCount)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(WidgetDesign.tertiaryText)
                }
                Text("\(snap.totalIndexed)")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(WidgetDesign.fern)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .padding(.top, 8)
                Text(PMString("ext.widget.sources.indexed"))
                    .font(.system(size: 9.5))
                    .foregroundStyle(WidgetDesign.tertiaryText)
                    .padding(.bottom, 8)

                ForEach(shown) { source in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor(source.status))
                            .frame(width: 6, height: 6)
                        Text(source.name)
                            .font(.system(size: 10))
                            .foregroundStyle(WidgetDesign.secondaryText)
                            .lineLimit(1)
                        if family == .systemMedium {
                            Spacer(minLength: 4)
                            Text("\(source.songCount)")
                                .font(.system(size: 9.5, design: .rounded))
                                .foregroundStyle(WidgetDesign.tertiaryText)
                        }
                    }
                    .padding(.top, 3)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - All-time listening statistics

struct WrappedEntry: TimelineEntry {
    let date: Date
    let snapshot: WrappedSnapshot?
}

struct WrappedProvider: TimelineProvider {
    func placeholder(in context: Context) -> WrappedEntry {
        WrappedEntry(date: Date(), snapshot: Self.demo)
    }

    func getSnapshot(in context: Context, completion: @escaping (WrappedEntry) -> Void) {
        let snap = context.isPreview ? Self.demo : WrappedSnapshot.load()
        completion(WrappedEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WrappedEntry>) -> Void) {
        let entry = WrappedEntry(date: Date(), snapshot: WrappedSnapshot.load())
        completion(Timeline(entries: [entry], policy: reloadPolicy()))
    }

    static let demo = WrappedSnapshot(
        totalPlays: 12842,
        totalSeconds: 847 * 3600,
        topArtist: PMString("ext.widget.demo.topArtist"),
        topSong: PMString("ext.widget.demo.topSong")
    )
}

struct YearInReviewWidget: Widget {
    let kind = "YearInReviewWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WrappedProvider()) { entry in
            WrappedWidgetView(entry: entry)
        }
        .contentMarginsDisabled()
        .configurationDisplayName(PMString("ext.widget.wrapped.displayName"))
        .description(PMString("ext.widget.wrapped.description"))
        .supportedFamilies([.systemMedium])
    }
}

struct WrappedWidgetView: View {
    let entry: WrappedEntry

    var body: some View {
        ZStack {
            if let snap = entry.snapshot {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: PMString("ext.widget.wrapped.brand"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WidgetDesign.secondaryText)
                    Text(verbatim: snap.headline)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(WidgetDesign.strongText)
                        .padding(.top, 6)
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(snap.topArtist.map { PMString("ext.widget.wrapped.topArtist", $0) } ?? PMString("ext.widget.wrapped.viewReport"))
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(WidgetDesign.secondaryText)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: PMString("ext.widget.wrapped.brand"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WidgetDesign.secondaryText)
                    Spacer()
                    Text(PMString("ext.widget.wrapped.empty.title"))
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(WidgetDesign.strongText)
                    Text(PMString("ext.widget.wrapped.empty.subtitle"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WidgetDesign.secondaryText)
                        .padding(.top, 4)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .containerBackground(for: .widget) { WidgetCanvasBackground() }
    }
}
