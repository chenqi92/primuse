import SwiftUI
import PrimuseKit

struct ListeningHistoryView: View {
    typealias Timeline = ListeningHistoryTimeline<PlayHistoryStore.Entry>

    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @State private var model: Model
    @State private var calendar = ListeningCalendar.current
    @State private var today = ListeningCalendar.current.startOfDay(for: Date())
    private var store: PlayHistoryStore { .shared }

    init(model: Model = Model()) {
        _model = State(initialValue: model)
    }

    @MainActor @Observable
    final class Model {
        var timeline: Timeline?
        var totals: [Date:ListeningLedger.Total] = [:]
        var hasPrevious = false
        var hasNext = false
        var first: PlayHistoryStore.Entry?
        var last: PlayHistoryStore.Entry?
        var page = 0
        var loading = false
        var generation: UInt64 = 0
        var refreshFailed = false
        // crash-pattern: allow song-id-collection-property 仅当前页 50 条历史的本机候选
        var resolvedSongIDs: [String: String] = [:]
        fileprivate var loaded: Request?
    }

    fileprivate struct Request: Equatable {
        let history: PlayHistoryStore.SnapshotRevision
        let clearedAt: Date?
        let calendar: Calendar
    }

    private var request: Request {
        Request(history: store.snapshotRevision, clearedAt: store.clearedAt, calendar: calendar)
    }

    /// 时间线出来以后才认按原 ID 找不到的歌:认的时候要扫一遍曲库歌名,时间线不等它。
    /// 曲库进了歌、删了歌才重认;这页开着时新记下的播放是本机的歌,不为它重认。
    private struct ResolutionRequest: Equatable {
        let hasTimeline: Bool
        let first: String?
        let last: String?
        let libraryCollection: Int
        let catalogMembership: UInt64
    }

    private var resolutionRequest: ResolutionRequest {
        ResolutionRequest(
            hasTimeline: model.timeline != nil, first: model.first?.id, last: model.last?.id,
            libraryCollection: library?.visibleSongCollectionRevision ?? 0,
            catalogMembership: library?.catalogHost?.revisions.membership ?? 0
        )
    }

    var body: some View {
        Group {
            if let timeline = model.timeline {
                if timeline.count == 0 {
                    ContentUnavailableView("no_recorded_playback", systemImage: "clock.arrow.circlepath")
                } else {
                    historyList
                }
            } else if model.refreshFailed {
                Button("retry") { Task { await refresh(request) } }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.refreshFailed, model.timeline != nil {
                Button("retry") { Task { await refresh(request) } }
                    .buttonStyle(.bordered)
                    .padding()
                    .frame(maxWidth: .infinity)
            }
        }
        .pmExtendsUnderVerticalBar()
        #if os(iOS)
        .navigationTitle("stats_title")
        #endif
        .task(id: request) { await refresh(request) }
        .onDisappear {
            model.generation &+= 1
            model.loading = false
        }
        .task(id: resolutionRequest) { await resolveMissingSongs(resolutionRequest) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            today = calendar.startOfDay(for: Date())
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            refreshCalendar()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            refreshCalendar()
        }
    }

    private var historyList: some View {
        List {
            if model.hasPrevious {
                Button { Task { await refresh(request, moving: -1) } } label: {
                    Label("keyboard_shortcut_navigate_back", systemImage: "chevron.up")
                }.disabled(model.loading)
            }
            ForEach(model.timeline?.days ?? []) { day in
                Section {
                    ForEach(day.entries) { entry in
                        ListeningHistoryRow(entry: entry, resolvedSongID: model.resolvedSongIDs[entry.songID])
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                } header: {
                    dayHeader(day)
                        .textCase(nil)
                        .listRowInsets(EdgeInsets())
                }
            }
            if model.hasNext {
                Button { Task { await refresh(request, moving: 1) } } label: {
                    Label("keyboard_shortcut_navigate_forward", systemImage: "chevron.down")
                }.disabled(model.loading)
            }
        }
        .id(model.page)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 1000)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("statistics.history.list")
    }

    private func dayHeader(_ day: Timeline.Day) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(dayTitle(day.date)).font(.headline)
                Spacer(minLength: 16)
                daySummary(day)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(dayTitle(day.date)).font(.headline)
                daySummary(day)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func daySummary(_ day: Timeline.Day) -> some View {
        HStack(spacing: 12) {
            Text(ListeningRankText.playCount(model.totals[day.date]?.count ?? day.playCount))
            Text(ListeningRankText.duration(model.totals[day.date]?.seconds ?? day.listenedSeconds))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func dayTitle(_ date: Date) -> String {
        if calendar.isDate(date, inSameDayAs: today) { return String(localized: "podcast_date_today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(date, inSameDayAs: yesterday) { return String(localized: "podcast_date_yesterday") }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .current
        formatter.setLocalizedDateFormatFromTemplate(
            calendar.component(.year, from: date) == calendar.component(.year, from: today) ? "MMMEd" : "yMMMEd"
        )
        return formatter.string(from: date)
    }

    private func refreshCalendar() {
        calendar = ListeningCalendar.current
        today = calendar.startOfDay(for: Date())
    }

    private func refresh(_ request: Request, moving: Int = 0) async {
        guard !Task.isCancelled, request == self.request else { return }
        if moving != 0 {
            guard !model.loading, request == model.loaded,
                  moving > 0 ? model.hasNext : model.hasPrevious else { return }
        } else if request == model.loaded {
            model.refreshFailed = false
            return
        }
        model.generation &+= 1
        let generation = model.generation
        var isCurrent: Bool { !Task.isCancelled && generation == model.generation && request == self.request }
        let first = model.first, last = model.last
        model.loading = true
        model.refreshFailed = false
        defer { if generation == model.generation { model.loading = false } }
        do {
            let ledger = try await store.historyDatabase()
            guard isCurrent else { return }
            let (entries, totals, more) = try await Task.detached(priority: .userInitiated) {
                let records = try ledger.page(
                    before: moving > 0 ? last.map { ($0.playedAt,$0.id) } : nil,
                    after: moving < 0 ? first.map { ($0.playedAt,$0.id) } : nil, limit: 51
                )
                let page = moving < 0 ? records.suffix(50) : records.prefix(50)
                let entries = page.map(PlayHistoryStore.Entry.init(play:))
                let totals = try ledger.dayTotals(entries.map(\.playedAt),calendar:request.calendar)
                return (entries,totals,records.count > 50)
            }.value
            guard isCurrent else { return }
            if moving != 0, entries.isEmpty {
                if moving > 0 { model.hasNext = false } else { model.hasPrevious = false }
                return
            }
            model.timeline = Timeline(entries:entries,calendar:request.calendar,
                                      playedAt:{ $0.playedAt },listenedSeconds:{ $0.listenedSec })
            model.totals = totals
            model.resolvedSongIDs = [:]
            model.hasPrevious = moving > 0 || (moving < 0 && more)
            model.hasNext = moving < 0 || more
            model.page = moving == 0 ? 0 : model.page + moving
            model.first = entries.first
            model.last = entries.last
            model.loaded = request
        } catch {
            guard isCurrent else { return }
            if moving == 0 { model.refreshFailed = true }
            plog("Listening history: \(error.localizedDescription)")
        }
    }

    private func resolveMissingSongs(_ request: ResolutionRequest) async {
        guard let library, request.hasTimeline else { return }
        // 曲库连着变几次(扫描进歌)时只认最后一次。
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        guard let entries = model.timeline?.days.flatMap(\.entries),
              let candidates = await PlayHistoryStore.resolveMissingSongIDs(for: entries, in: library),
              !Task.isCancelled, request == resolutionRequest else { return }
        var resolved: [String: String] = [:]
        for (historyID, ids) in candidates {
            if let match = ids.first(where: { library.unobservedVisibleSong(id: $0)?.isPlayable == true })
                ?? ids.first(where: { library.unobservedVisibleSong(id: $0) != nil }) {
                resolved[historyID] = match
            }
        }
        model.applyResolution(resolved)
    }
}

private extension ListeningHistoryView.Model {
    func applyResolution(_ resolvedSongIDs: [String: String]) {
        guard self.resolvedSongIDs != resolvedSongIDs else { return }
        self.resolvedSongIDs = resolvedSongIDs
    }
}

private struct ListeningHistoryRow: View {
    let entry: PlayHistoryStore.Entry
    var resolvedSongID: String? = nil
    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    @Environment(SourcesStore.self) private var sourcesStore

    var body: some View {
        let song = resolvedSong
        let canPlay = song?.isPlayable == true && player != nil
        return HStack(spacing: 0) {
            if canPlay {
                Button {
                    guard let song = resolvedSong, song.isPlayable, let player else { return }
                    Task { await player.play(queue: [song], startingAt: 0) }
                } label: {
                    historyRowLabel(entry, song: song)
                }
                .buttonStyle(.plain)
            } else {
                historyRowLabel(entry, song: song)
                    .opacity(0.5)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
        .accessibilityElement(children: .combine)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                Divider()
            }
            .padding(.leading, 76)
            .padding(.trailing, 20)
        }
    }

    private var resolvedSong: Song? {
        if let song = library?.visibleSong(id: resolvedSongID ?? entry.songID) { return song }
        return PlayHistoryStore.shared.resolvedSong(for: entry, in: library)
    }

    private func historyRowLabel(_ entry: PlayHistoryStore.Entry, song: Song?) -> some View {
        // 有声书按播放页、锁屏的写法显示章节名和书名。
        let spoken = SpokenWordBookSupport.recordedNames(entry, song: song, library: library)
        return HStack(alignment: .center, spacing: 12) {
            ListeningRankArtwork(song: song, size: 44, cornerRadius: 7)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: spoken?.itemTitle ?? entry.songTitle)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !entry.artistName.isEmpty {
                    Text(entry.artistName)
                        .font(.subheadline)
                        .lineLimit(1)
                }
                let detailText = details(entry, song: song, album: spoken.map { $0.part == nil ? "" : $0.title })
                if !detailText.isEmpty {
                    Text(verbatim: detailText)
                        .font(.caption)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 5) {
                Text(entry.playedAt, style: .time)
                    .font(.subheadline.monospacedDigit())
                Text(String(format: String(localized: "stats_history_listened_format"),
                            ListeningRankText.duration(entry.listenedSec)))
                    .font(.caption)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func details(_ entry: PlayHistoryStore.Entry, song: Song?, album: String?) -> String {
        [album ?? entry.albumTitle, sourcesStore.source(id: song?.sourceID ?? entry.sourceID)?.name ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
