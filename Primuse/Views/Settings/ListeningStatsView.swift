import SwiftUI
import PrimuseKit

enum ListeningStatsStyle: String, CaseIterable, Identifiable, Sendable {
    case report
    case charts
    case history

    static let storageKey = "primuse.stats.style.v1"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .report: String(localized: "stats_style_report")
        case .charts: String(localized: "stats_style_charts")
        case .history: String(localized: "stats_style_history")
        }
    }

    var systemImage: String {
        switch self {
        case .report: "book.closed"
        case .charts: "chart.bar.xaxis"
        case .history: "clock.arrow.circlepath"
        }
    }
}

struct ListeningStatsStyleMenu: View {
    @AppStorage(ListeningStatsStyle.storageKey) private var style = ListeningStatsStyle.report

    var body: some View {
        Menu {
            Picker("stats_style_title", selection: $style) {
                ForEach(ListeningStatsStyle.allCases) { option in
                    Label(option.title, systemImage: option.systemImage).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(style.title, systemImage: style.systemImage)
        }
        .accessibilityLabel("stats_style_title")
        .accessibilityValue(style.title)
        .accessibilityIdentifier("statistics.viewStyle")
    }
}

struct ListeningStatsScreen: View {
    @AppStorage(ListeningStatsStyle.storageKey) private var style = ListeningStatsStyle.report
    @State private var model: Model
    private let initialRange: PlayHistoryStore.Range?
    private let showsStylePicker: Bool

    init(
        model: Model = Model(),
        initialRange: PlayHistoryStore.Range? = nil,
        showsStylePicker: Bool = true
    ) {
        _model = State(initialValue: model)
        self.initialRange = initialRange
        self.showsStylePicker = showsStylePicker
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if showsStylePicker {
                HStack {
                    Spacer()
                    ListeningStatsStyleMenu()
                        .fixedSize()
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 48)
                Divider()
            }
            #endif
            selectedContent
        }
        .task {
            YearlyReportArtworkService.shared.ensureAvailable()
        }
        #if os(iOS)
        .navigationTitle("stats_title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsStylePicker {
                ToolbarItem(placement: .topBarTrailing) {
                    ListeningStatsStyleMenu()
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch style {
        case .report:
            ListeningStatsView(initialRange: initialRange, model: model.report)
        case .charts:
            #if os(macOS)
            ListeningStatsChartsView(initialRange: initialRange, model: model.charts)
            #else
            ListeningStatsChartsView(initialRange: initialRange)
            #endif
        case .history:
            ListeningHistoryView(model: model.history)
        }
    }

    /// Mac 把它放在页面外面，切走再回来不用重算。
    @MainActor
    final class Model {
        let report = ListeningStatsView.Model()
        let history = ListeningHistoryView.Model()
        #if os(macOS)
        let charts = ListeningStatsChartsView.Model()
        #endif

        init() {}
    }
}

/// 与首页和图表共享排行与总量。最近的状态固定取本机近 30 天，不随历史区间改变。
struct ListeningStatsView: View {
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MusicLibrary.self) private var library: MusicLibrary?
    @Environment(ServerListeningStatsService.self) private var stats: ServerListeningStatsService?
    @AppStorage(ArtistNameConfiguration.storageKey) private var artistNameConfigurationData: Data?
    @State private var scope: ListeningReportScope
    @State private var model: Model
    @State private var statsCalendar = ListeningCalendar.current
    @State private var refreshGeneration = 0
    @State private var showClearConfirm = false
    private let store: PlayHistoryStore

    init(
        initialRange: PlayHistoryStore.Range? = nil,
        model: Model = Model(),
        history: PlayHistoryStore = .shared
    ) {
        var initialYear: Int?
        #if DEBUG
        // 截图钩子：`PRIMUSE_DEBUG_STATS_YEAR=2025` 直接打开那一年的报告。
        if let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_STATS_YEAR"] {
            initialYear = Int(raw)
        }
        #endif
        _scope = State(initialValue: ListeningReportScope(range: initialRange ?? .all, selectedYear: initialYear))
        _model = State(initialValue: model)
        self.store = history
    }

    var body: some View {
        let snapshot = model.snapshot?.scope == scope ? model.snapshot : nil
        let trigger = refreshTrigger
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                if let snapshot {
                    if let report = snapshot.report {
                        YearlyReportPages(
                            data: report,
                            mood: report.isInProgress
                                ? YearlyReportMood(signals: snapshot.mood, recentPlayDates: snapshot.recentPlayDates, clearedAt: store.clearedAt)
                                : nil,
                            spokenWordSeconds: snapshot.spokenWordSeconds
                        ) {
                            rangeHeader(snapshot)
                        } footer: {
                            if snapshot.hasHistory { footer }
                        }
                    } else {
                        emptyReport(snapshot)
                    }
                } else if model.readFailed {
                    LibraryReadFailedView { refreshGeneration &+= 1 }
                        .padding(.vertical, 80)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 120)
                }
            }
            #if os(macOS)
            .scrollIndicators(.hidden)
            #endif
            #if DEBUG
            .task(id: snapshot?.report?.scope) { await debugScroll(proxy) }
            #endif
        }
        // iPhone Duo 竖栏：卡片和按钮停在竖栏左侧，横滑的一排铺到屏幕右缘。
        .pmExtendsUnderVerticalBar()
        .background {
            if let report = snapshot?.report {
                let tones = YearlyReportPages<EmptyView, EmptyView>.edgeTones(of: report)
                YearlyReportBackdrop(top: tones.top, bottom: tones.bottom)
            } else {
                YearlyReportBackdrop(top: .cover, bottom: .cover)
            }
        }
        #if os(iOS)
        .navigationTitle("stats_title")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            YearlyReportArtworkService.shared.ensureAvailable()
        }
        .task(id: trigger) {
            await refresh(trigger: trigger)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            refreshGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            statsCalendar = ListeningCalendar.current
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            statsCalendar = ListeningCalendar.current
        }
        .alert("stats_clear_confirm", isPresented: $showClearConfirm) {
            Button("delete", role: .destructive) { clearHistory() }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("stats_clear_recap_message")
        }
    }

    #if DEBUG
    /// 截图钩子：`PRIMUSE_DEBUG_STATS_SCROLL=<章节>`（cover、artists、songs、taste、time、moments、
    /// month、sources、personality、closing，或 albums 即最常听的专辑）在报告算好后滚过去；
    /// 模拟器没法用命令行滚动。
    private func debugScroll(_ proxy: ScrollViewProxy) async {
        guard model.snapshot?.report != nil,
              let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_STATS_SCROLL"] else { return }
        try? await Task.sleep(for: .seconds(1.5))
        guard !Task.isCancelled else { return }
        if raw == "albums" {
            // 专辑横排在歌曲那一章最下面：把这一章的底边对到屏幕底边。
            proxy.scrollTo(YearlyChapterKind.songs, anchor: .bottom)
        } else if let chapter = YearlyChapterKind(rawValue: raw) {
            proxy.scrollTo(chapter, anchor: .top)
        }
    }
    #endif

    private func rangeHeader(_ snapshot: Snapshot) -> some View {
        let year = statsCalendar.component(.year, from: Date())
        let ranges = [PlayHistoryStore.Range.all, .week, .month, .year].map { ListeningReportScope(range: $0) }
        let past = snapshot.years.filter { $0 < year }.map { ListeningReportScope(range: .year, selectedYear: $0) }
        return VStack(spacing: 10) {
            RecapPillPicker(options: ranges + past, selection: $scope, scrolls: true, centersWhenFitting: true) {
                Text(verbatim: $0.label)
            }
            .accessibilityIdentifier("statistics.report.range")
            MergedListeningNotesView(notes: snapshot.notes)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            YearlyReportArtworkInlineBanner()
        }
        .frame(maxWidth: .infinity)
    }

    private func emptyReport(_ snapshot: Snapshot) -> some View {
        VStack(spacing: 14) {
            rangeHeader(snapshot)
            YearlyArtView(art: YearlyArt(name: "decor_overview_hourglass", fallbackSymbol: "hourglass", maxWidth: 180, maxHeight: 160))
                .padding(.top, 28)
            if snapshot.hasHistory {
                Text("stats_chart_no_activity")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                footer.padding(.top, 36)
            } else {
                Text("stats_empty_title")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                Text("stats_empty_desc")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, RecapStyle.horizontalPadding)
        .padding(.vertical, 32)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 页尾

    private var footer: some View {
        VStack(spacing: 8) {
            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label("stats_clear_action", systemImage: "trash")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            Text("stats_recap_privacy_footer")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    @MainActor
    static func clearAllHistory() {
        PlayHistoryStore.shared.clearAll()
        ListeningMoodStore.shared.clear()
        #if os(macOS)
        MacWidgetDataPublisher.clearListeningStatistics()
        #endif
    }

    private func clearHistory() {
        Self.clearAllHistory()
        model.snapshot = nil
        model.trigger = nil
        scope = .init(range: .all)
        refreshGeneration &+= 1
    }
}

// MARK: - 数据

extension ListeningStatsView {
    @MainActor
    @Observable
    final class Model {
        var snapshot: Snapshot?
        fileprivate var trigger: RefreshTrigger?
        var readFailed = false

        init() {}
    }

    fileprivate struct RefreshTrigger: Equatable {
        let scope: ListeningReportScope
        let day: Date
        let calendar: Calendar
        let generation: Int
        let history: PlayHistoryStore.SnapshotRevision
        let libraryReady: Bool
        let libraryRevision: Int?
        let artistConfiguration: Data?
        let sources: [String]
        let deleted: [String]
        let serverRevision: Int
    }

    struct Snapshot: Sendable {
        let scope: ListeningReportScope
        let years: [Int]
        let report: YearlyReportData?
        let hasHistory: Bool
        let spokenWordSeconds: TimeInterval
        let mood: ListeningMoodSignals
        let recentPlayDates: [Date]
        let notes: MergedListeningNotes
    }

    private var refreshTrigger: RefreshTrigger {
        RefreshTrigger(
            scope: scope, day: statsCalendar.startOfDay(for: Date()), calendar: statsCalendar,
            generation: refreshGeneration, history: store.snapshotRevision, libraryReady: library?.isReady ?? false,
            libraryRevision: library.map { MergedListeningServers.membershipRevision(of: $0) },
            artistConfiguration: artistNameConfigurationData,
            sources: sourcesStore.sources.map {
                [$0.id, $0.name, String($0.isEnabled), String($0.isDeleted), ServerListeningStatsFingerprint.configuration(for: $0)].joined(separator: ":")
            },
            deleted: YearlyReportAnalyzer.deletedSources(in: sourcesStore).map(\.id),
            serverRevision: stats?.snapshotsRevision ?? 0
        )
    }

    private func refresh(trigger: RefreshTrigger) async {
        guard model.trigger != trigger || model.snapshot == nil else { return }
        model.readFailed = false
        let calendar = trigger.calendar
        let now = Date()
        let scope = trigger.scope
        let live = sourcesStore.sources
        let deleted = YearlyReportAnalyzer.deletedSources(in: sourcesStore)
        let servers = live.filter { $0.isEnabled && !$0.isDeleted && $0.type.serverListeningStatsCapability != .unavailable }
        do {
            let input = try await store.reportInput(
                range: scope.range, selectedYear: scope.selectedYear, calendar: calendar, now: now,
                library: library, sources: servers, stats: stats,
                artistNameConfiguration: ArtistNameConfiguration.load(from: .standard)
            )
            guard !Task.isCancelled, trigger == refreshTrigger else { return }
            let task = Task.detached(priority: .userInitiated) {
                let analysis = try YearlyReportAnalyzer.compute(
                    input: input, scope: scope, now: now, calendar: calendar, live: live, deleted: deleted
                )
                try Task.checkCancellation()
                let mood = Self.mood(from: input.recent, now: now, calendar: calendar)
                return (analysis, mood)
            }
            let (analysis, mood) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled, trigger == refreshTrigger else { return }
            var report = analysis.report
            if var data = report {
                let attribution = try await YearlyReportAnalyzer.attributeSources(
                    analysis: analysis, live: live, deleted: deleted, library: library
                )
                YearlyReportAnalyzer.resolveSources(in: &data, attribution: attribution, sourcesStore: sourcesStore)
                report = data
            }
            guard !Task.isCancelled, trigger == refreshTrigger else { return }
            model.trigger = trigger
            model.snapshot = Snapshot(
                scope: scope, years: input.years, report: report, hasHistory: input.snapshot.hasHistory,
                spokenWordSeconds: input.snapshot.spokenWordSec, mood: mood,
                recentPlayDates: input.recent.prefix(60).map(\.playedAt), notes: input.notes
            )
        } catch {
            guard !Task.isCancelled, trigger == refreshTrigger else { return }
            model.snapshot = nil
            model.trigger = nil
            model.readFailed = true
            plog("Listening statistics unavailable: \(error.localizedDescription)")
        }
    }

    nonisolated private static func mood(
        from recent: [PlayHistoryStore.Entry], now: Date, calendar: Calendar
    ) -> ListeningMoodSignals {
        var traits: [String: ListeningRecapSongTraits] = [:]
        let events = recent.map { entry in
            if traits[entry.songID] == nil, let content = entry.content {
                traits[entry.songID] = .init(
                    genre: content.genre, year: content.year, duration: content.duration,
                    format: content.filePath.flatMap { AudioFormat.from(fileExtension: ($0 as NSString).pathExtension) }
                )
            }
            return ListeningRecapEvent(
                songID: entry.songID, title: entry.songTitle, artist: entry.artistName, album: entry.albumTitle,
                playedAt: entry.playedAt, seconds: entry.listenedSec
            )
        }
        return ListeningMoodSignals.make(events: events, traits: traits, now: now, calendar: calendar)
    }
}

// MARK: - 听歌统计插画下载入口

struct YearlyReportArtworkInlineBanner: View {
    private var service: YearlyReportArtworkService { .shared }

    var body: some View {
        switch service.state {
        case .ready, .unsupportedSystem:
            EmptyView()
        case .notDownloaded:
            Button {
                service.downloadArtwork()
            } label: {
                Label(
                    String(
                        format: String(localized: "yearly_artwork_download_inline_format"),
                        YearlyReportArtworkPack.formattedDownloadSize
                    ),
                    systemImage: "arrow.down.circle"
                )
                .font(.footnote.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("yearlyArtwork.inlineDownload")
        case .downloading(let fraction):
            HStack(spacing: 8) {
                if fraction > 0 {
                    ProgressView(value: fraction)
                        .frame(maxWidth: 120)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    service.cancelDownload()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("cancel"))
            }
            .accessibilityIdentifier("yearlyArtwork.inlineDownloading")
        case .failed:
            VStack(spacing: 4) {
                Button {
                    service.downloadArtwork()
                } label: {
                    Label("lyrics_translation_local_retry", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if let reason = service.failureReason {
                    Text(verbatim: reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("yearlyArtwork.inlineRetry")
        }
    }
}

struct YearlyReportArtworkSettingsRow: View {
    private var service: YearlyReportArtworkService { .shared }
    @State private var showsRemovalConfirmation = false

    var body: some View {
        if service.isEligibleForControls {
            LabeledContent {
                control
            } label: {
                Text("yearly_artwork_title")
                if service.state == .failed, let reason = service.failureReason {
                    Text(verbatim: reason)
                }
            }
            .accessibilityIdentifier("storage.yearlyArtwork")
            .task { await service.refreshAvailability() }
            .confirmationDialog(
                "yearly_artwork_remove_confirm",
                isPresented: $showsRemovalConfirmation,
                titleVisibility: .visible
            ) {
                Button("yearly_artwork_remove", role: .destructive) {
                    Task { await service.removeArtwork() }
                }
                Button("cancel", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private var control: some View {
        switch service.state {
        case .notDownloaded:
            Button {
                service.downloadArtwork()
            } label: {
                Text(String(
                    format: String(localized: "lyrics_translation_local_download_size_format"),
                    YearlyReportArtworkPack.formattedDownloadSize
                ))
            }
            .buttonStyle(.borderless)
        case .downloading(let fraction):
            HStack(spacing: 8) {
                if fraction > 0 {
                    ProgressView(value: fraction)
                        .frame(maxWidth: 110)
                } else {
                    ProgressView()
                }
                Button {
                    service.cancelDownload()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("cancel"))
            }
        case .failed:
            Button("lyrics_translation_local_retry") {
                service.downloadArtwork()
            }
            .buttonStyle(.borderless)
        case .ready:
            HStack(spacing: 10) {
                Text("lyrics_translation_local_ready")
                    .foregroundStyle(.secondary)
                Button("yearly_artwork_remove", role: .destructive) {
                    showsRemovalConfirmation = true
                }
                .buttonStyle(.borderless)
            }
        case .unsupportedSystem:
            EmptyView()
        }
    }
}

#if os(macOS)
struct YearlyReportArtworkMacSettingsRow: View {
    private var service: YearlyReportArtworkService { .shared }
    @State private var showsRemovalConfirmation = false

    var body: some View {
        if service.isEligibleForControls {
            MacSTRow(
                String(localized: "yearly_artwork_title"),
                hint: service.state == .failed ? service.failureReason : nil,
                hintLineLimit: 3
            ) {
                control
            }
            .settingsAnchor("storage.yearlyArtwork")
            .task { await service.refreshAvailability() }
            .confirmationDialog(
                "yearly_artwork_remove_confirm",
                isPresented: $showsRemovalConfirmation,
                titleVisibility: .visible
            ) {
                Button("yearly_artwork_remove", role: .destructive) {
                    Task { await service.removeArtwork() }
                }
                Button("cancel", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private var control: some View {
        switch service.state {
        case .notDownloaded:
            MacSTButton(title: String(
                format: String(localized: "lyrics_translation_local_download_size_format"),
                YearlyReportArtworkPack.formattedDownloadSize
            )) {
                service.downloadArtwork()
            }
        case .downloading(let fraction):
            if fraction > 0 {
                ProgressView(value: fraction)
                    .frame(width: 96)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            MacSTButton(title: String(localized: "cancel")) {
                service.cancelDownload()
            }
        case .failed:
            MacSTButton(title: String(localized: "lyrics_translation_local_retry")) {
                service.downloadArtwork()
            }
        case .ready:
            Text("lyrics_translation_local_ready")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            MacSTButton(title: String(localized: "yearly_artwork_remove"), destructive: true) {
                showsRemovalConfirmation = true
            }
        case .unsupportedSystem:
            EmptyView()
        }
    }
}
#endif
