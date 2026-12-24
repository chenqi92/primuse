#if os(tvOS)
import SwiftUI
import Network
import PrimuseKit

@MainActor
@Observable
final class TVMedleyNetworkState {
    static let shared = TVMedleyNetworkState()
    private let monitor = NWPathMonitor()
    var isMetered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor [weak self] in self?.isMetered = metered }
        }
        monitor.start(queue: DispatchQueue(label: "primuse.tv.medley.network"))
    }
}

struct TVMedleySettingsView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MedleyDataUsagePolicy.promptDisabledKey) private var promptDisabled = false

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Text("medley_title").tvFont(.pageTitle)
                Text("medley_segment_length").tvFont(.rowTitle)
                TVButtonFlow(spacing: 22, lineSpacing: 22) {
                    ForEach(MedleySegmentPolicy.segmentChoices, id: \.self) { choice in
                        let isSelected = store.medleySegmentChoice == choice
                        TVPillButton(title: choice == MedleySegmentPolicy.automaticSegmentChoice
                                        ? String(localized: "medley_segment_automatic")
                                        : String(format: String(localized: "seconds_value_format"), choice),
                                     systemImage: isSelected ? "checkmark.circle.fill" : "circle") {
                            store.setMedleySegmentChoice(choice)
                        }
                        .accessibilityIdentifier(choice == MedleySegmentPolicy.automaticSegmentChoice
                                                    ? "tv.medley.seconds.auto" : "tv.medley.seconds.\(choice)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityHint(Text("medley_settings_footer"))
                    }
                }
                Toggle("medley_prefers_playback_range", isOn: Binding(
                    get: { store.medleyPrefersPlaybackRange },
                    set: { store.setMedleyPrefersPlaybackRange($0) }
                ))
                .accessibilityIdentifier("tv.medley.prefersPlaybackRange")
                .accessibilityHint(Text("medley_prefers_playback_range_hint"))
                .padding(.top, 24)
                Toggle("medley_data_prompt_toggle", isOn: Binding(get: { !promptDisabled }, set: { promptDisabled = !$0 }))
            }
            .foregroundStyle(TVColor.text)
            .frame(maxWidth: 1400, alignment: .leading)
            .padding(70)
        }
        .onExitCommand { dismiss() }
    }
}

struct TVMedleyButton: View {
    @Environment(TVStore.self) private var store
    // crash-pattern: allow song-id-collection-property 单张专辑/歌单/流派详情页触发串烧的有界 ID
    private let staticSongIDs: [String]?
    private let resolveSongIDs: (@MainActor () async -> [String]?)?
    private let explicitAvailability: Bool?
    var onStarted: () -> Void = {}
    @State private var pendingIDs: [String]?
    @State private var tapRead = TVTapRead()

    init(songIDs: [String], onStarted: @escaping () -> Void = {}) {
        self.staticSongIDs = songIDs
        self.resolveSongIDs = nil
        self.explicitAvailability = nil
        self.onStarted = onStarted
    }

    /// `resolveSongIDs` 按下才读,nil 是目录此刻答不了(见 `TVTapRead`)。
    init(isAvailable: Bool, resolveSongIDs: @escaping @MainActor () async -> [String]?, onStarted: @escaping () -> Void = {}) {
        self.staticSongIDs = nil
        self.resolveSongIDs = resolveSongIDs
        self.explicitAvailability = isAvailable
        self.onStarted = onStarted
    }

    private var canStart: Bool {
        if let explicitAvailability { return explicitAvailability }
        return store.canPlayMedley(songIDs: staticSongIDs ?? [])
    }

    var body: some View {
        TVPillButton(title: String(localized: "medley_play_selection"), systemImage: "rectangle.stack.badge.play") {
            if let resolveSongIDs { tapRead.start(resolveSongIDs) { pendingIDs = $0 } } else { pendingIDs = staticSongIDs ?? [] }
        }
        .disabled(!canStart)
        .accessibilityIdentifier("tv.medley.start")
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingIDs, tapRead: tapRead, onStarted: onStarted))
    }
}

struct TVMedleyConfirmation: ViewModifier {
    @Environment(TVStore.self) private var store
    @Binding var pendingIDs: [String]?
    /// 这一页按下才读的那一份:离开这一页就作废。
    var tapRead: TVTapRead?
    var onStarted: () -> Void = {}
    @State private var showsConfirmation = false

    func body(content: Content) -> some View {
        content
            .onAppear { _ = TVMedleyNetworkState.shared }
            .onDisappear { tapRead?.cancel() }
            .onChange(of: pendingIDs) { _, ids in
                guard let ids else { return }
                if store.medleyNeedsDataUsageConfirmation(songIDs: ids) { showsConfirmation = true }
                else { start() }
            }
            .confirmationDialog("medley_data_title", isPresented: $showsConfirmation, titleVisibility: .visible) {
                Button("medley_data_continue") { start() }
                Button("medley_data_dont_ask") {
                    UserDefaults.standard.set(true, forKey: MedleyDataUsagePolicy.promptDisabledKey)
                    start()
                }
                Button("cancel", role: .cancel) { pendingIDs = nil }
            } message: { Text("medley_data_message") }
    }

    private func start() {
        guard let ids = pendingIDs else { return }
        pendingIDs = nil
        if store.playMedley(songIDs: ids) { onStarted() }
    }
}

@MainActor
@Observable
final class TVLibraryMedleyEligibilityState {
    var revision: UInt64 = 0
    @ObservationIgnored var entries: [ObjectIdentifier: (key: Key, value: Bool)] = [:]
    @ObservationIgnored var tasks: [ObjectIdentifier: (key: Key, task: Task<Void, Never>)] = [:]

    init() {}
}

extension TVLibraryMedleyEligibilityState {
    static let shared = TVLibraryMedleyEligibilityState()

    struct Key: Equatable, Sendable {
        let storeID: ObjectIdentifier
        let contentRevision: Int
        let catalogSongsRevision: UInt64
        let songReplacementToken: UUID
        let spokenWordRevision: Int
        let ambientRevision: UInt64
        let eligibleSources: [String]
    }

    func lookup(_ key: Key) -> Bool? {
        guard let entry = entries[key.storeID], entry.key == key else { return nil }
        return entry.value
    }

    func lastKnownValue(for storeID: ObjectIdentifier) -> Bool {
        entries[storeID]?.value ?? false
    }

    func store(_ value: Bool, for key: Key) {
        if entries.count >= 8 { entries.removeAll(keepingCapacity: true) }
        entries[key.storeID] = (key, value)
    }

    func scheduleCatalogCheck(
        for key: Key,
        reader: LibraryCatalogReader,
        eligibleSourceIDs: Set<String>,
        nonMusicSongIDs: Set<String>
    ) {
        if let existing = tasks[key.storeID], existing.key == key { return }
        tasks[key.storeID]?.task.cancel()
        let task = Task { [weak self] in
            let eligible = (try? await reader.read { catalog -> Bool in
                var found = false
                try catalog.forEachSong(.visibleMusic) { _, song in
                    if !song.isCueTrack, song.mvPath == nil, !song.isStandaloneMusicVideo,
                       eligibleSourceIDs.contains(song.sourceID),
                       !nonMusicSongIDs.contains(song.id) {
                        found = true
                        return false
                    }
                    return true
                }
                return found
            }) ?? false
            guard !Task.isCancelled, let self, self.tasks[key.storeID]?.key == key else { return }
            self.tasks[key.storeID] = nil
            let previous = self.entries[key.storeID]?.value
            self.store(eligible, for: key)
            if previous != eligible {
                self.revision &+= 1
            }
        }
        tasks[key.storeID] = (key, task)
    }

    func waitForPendingCheck(for storeID: ObjectIdentifier) async {
        await tasks[storeID]?.task.value
    }
}

extension TVStore {
    private func libraryMedleyEligibilityContext() -> (key: TVLibraryMedleyEligibilityState.Key, eligibleSources: Set<String>)? {
        var eligibleSourceIDs: Set<String> = []
        for source in sourcesStore.allSources {
            if source.isEnabled, !source.isDeleted,
               !AppleMusicTVPlaybackPolicy.usesSystemPlayer(sourceType: source.type, sourceID: source.id) {
                eligibleSourceIDs.insert(source.id)
            }
        }
        // 首数还在主线程外读时不挡:下面那一轮主线程外的检查本来就要找到一首可见的音乐才给 true,没有音乐也是 false。
        guard !eligibleSourceIDs.isEmpty, knownMusicSongCount != 0 else { return nil }
        let key = TVLibraryMedleyEligibilityState.Key(
            storeID: ObjectIdentifier(self),
            contentRevision: libraryContentRevision,
            catalogSongsRevision: library.catalogHost?.revisions.songs ?? 0,
            songReplacementToken: library.songReplacementToken,
            spokenWordRevision: library.spokenWordClassificationRevision,
            ambientRevision: library.ambientContentRevision,
            eligibleSources: eligibleSourceIDs.sorted()
        )
        return (key, eligibleSourceIDs)
    }

    /// Preserves the exact `canIncludeInMedley` eligibility rule for Home's
    /// full-library Medley button without scanning the catalog synchronously on `@MainActor`.
    var canPlayLibraryMedley: Bool {
        _ = TVLibraryMedleyEligibilityState.shared.revision
        guard let context = libraryMedleyEligibilityContext() else { return false }
        let state = TVLibraryMedleyEligibilityState.shared
        if let cached = state.lookup(context.key) {
            return cached
        }
        if let host = library.catalogHost, host.revisions.isReadable {
            state.scheduleCatalogCheck(
                for: context.key,
                reader: host.reader,
                eligibleSourceIDs: context.eligibleSources,
                nonMusicSongIDs: library.nonMusicSongIDs
            )
            return state.lastKnownValue(for: context.key.storeID)
        }
        let eligible = library.catalogScopedSongs(.visibleMusic).contains { song in
            !song.isCueTrack && song.mvPath == nil && !song.isStandaloneMusicVideo
                && context.eligibleSources.contains(song.sourceID)
                && !library.nonMusicSongIDs.contains(song.id)
        }
        state.store(eligible, for: context.key)
        return eligible
    }

    func refreshLibraryMedleyEligibility() async -> Bool {
        _ = canPlayLibraryMedley
        await TVLibraryMedleyEligibilityState.shared.waitForPendingCheck(for: ObjectIdentifier(self))
        return canPlayLibraryMedley
    }

    /// 可见音乐的首数,只用主线程外读好的:目录计数(`presence`)、首页曲库概况里同一版目录上的那一份、计数模型;
    /// 目录可读、都还没读好时是 nil,不在主线程上数目录(冷启动时数一遍要几百毫秒)。目录读不了时照旧(`musicSongCount`)。
    var knownMusicSongCount: Int? {
        _ = libraryContentRevision
        guard let host = library.catalogHost, host.revisions.isReadable else { return musicSongCount }
        if let presence = catalogLookups.presence() { return presence.musicSongCount }
        if let summary = homeLibrarySummaryCache.answer,
           summary.token == TVHomeLibrarySummary.Token(host: ObjectIdentifier(host), songs: host.revisions.songs) {
            return summary.musicSongCount
        }
        return LibraryCountsModel.musicSongCount(in: library)
    }
}
#endif
