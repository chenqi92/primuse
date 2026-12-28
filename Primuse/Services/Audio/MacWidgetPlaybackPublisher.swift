#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import PrimuseKit
import WidgetKit

extension MacWidgetLyricsPublisher {
    /// Reconciles `LyricsSnapshot.coverImageName` when `MacWidgetPlaybackPublisher`
    /// finishes writing `PlaybackState` + cover art after lyrics already published
    /// with a stale or `nil` cover name (`AUD-P2-6`).
    func synchronizeCoverImageName(_ coverImageName: String?, forSongID songID: String?) {
        guard enabled(), let songID, state()?.song?.id == songID else { return }
        if var snapshot = lastPublishedSnapshot, snapshot.songID == songID {
            guard snapshot.coverImageName != coverImageName else { return }
            snapshot.coverImageName = coverImageName
            lastPublishedSnapshot = snapshot
            publish(snapshot)
        } else if let disk = LyricsSnapshot.load(),
                  disk.songID == songID,
                  disk.coverImageName != coverImageName {
            refresh(force: true)
        }
    }
}

/// Immutable snapshot handed off by `AudioPlayerService` off-main to App Group widget storage.
struct MacWidgetPlaybackPublishRequest: Sendable {
    let currentSong: Song?
    let artistDisplayName: String?
    let isPlaying: Bool
    let sampledAt: Date
    let currentTime: TimeInterval
    let duration: TimeInterval
    // crash-pattern: allow song-id-collection-property active playback queue window IDs bounded by QueueWindowPolicy.windowLimit
    let queueSongIDs: [String]
    let playbackKind: PlaybackKind
    let radioStationID: String?
    let repeatMode: RepeatMode
    let isLiked: Bool?
    let spokenWord: SpokenWordPlaybackInfo?
    let listeningSpace: ListeningSpace?
    /// 在主线程上发出时的先后编号（见 `MacWidgetPlaybackPublisher.nextSequence()`）。
    var sequence: UInt64 = 0
    /// 有声书、播客的书名与章节名，和锁屏上写的是同一份；音乐为 nil。
    var names: SpokenWordPlayingNames?
    var playbackRate: Double = 1
}

/// Serial, latest-wins widget publisher for macOS.
///
/// The detached worker owns every potentially blocking App Group operation.
/// While it is running, new progress events replace `pending` instead of
/// spawning more writers. If macOS stalls one filesystem call, the player UI
/// remains responsive and the pending memory footprint stays bounded to one
/// snapshot.
actor MacWidgetPlaybackPublisher {
    static let shared = MacWidgetPlaybackPublisher(
        hasInstalledWidgets: { await MacWidgetPlaybackPublisher.queryHasInstalledWidgets() }
    )

    enum DisabledClearState: Equatable, Sendable {
        case nowPlayingOnly(clearedRecentAlbums: Bool)
        case syncDisabled
    }

    struct PublicationDependencies: Sendable {
        var syncEnabled: @Sendable () -> Bool
        var widgetEnabled: @Sendable (String) -> Bool
        var sharedDataScope: @Sendable () -> WidgetSharedDataScope
        var hasStoredPlaybackState: @Sendable () -> Bool
        var clearPlaybackState: @Sendable () -> Void
        var savePlaybackState: @Sendable (PlaybackState) -> Bool
        var recordRecentAlbum: @Sendable (RecentAlbumEntry) -> Bool
        var clearRecentAlbums: @Sendable () -> Bool
        var sharedCoverExists: @Sendable (String) -> Bool
        var writeCover: @Sendable (Song, String, Int, Bool, Data?) -> Bool
        var removeSharedCover: @Sendable (String) -> Bool
        var clearSharedAlbumCovers: @Sendable () -> Bool
        var clearSharedCovers: @Sendable () -> Bool
        var reloadAllTimelines: @Sendable () -> Void
        var logReceipts: @Sendable () -> Void
        var prefersFullBleedArtwork: @Sendable () -> Bool = { false }
        var publishFullBleedArtworkStyle: @Sendable (Bool) -> Bool = { _ in false }

        static let live = PublicationDependencies(
            syncEnabled: { WidgetSettings.syncEnabled() },
            widgetEnabled: { WidgetSettings.widgetEnabled($0) },
            sharedDataScope: { WidgetSettings.sharedDataScope() },
            hasStoredPlaybackState: {
                UserDefaults(suiteName: PrimuseConstants.appGroupIdentifier)?
                    .object(forKey: PrimuseConstants.playbackStateKey) != nil
            },
            clearPlaybackState: { PlaybackState.clear() },
            savePlaybackState: { $0.save() },
            recordRecentAlbum: { entry in
                let changed = RecentAlbumsStore.record(entry)
                _ = RecentAlbumsStore.pruneStaleCoverFiles(
                    keeping: Set(RecentAlbumsStore.load().compactMap(\.coverImageName))
                )
                return changed
            },
            clearRecentAlbums: { RecentAlbumsStore.clear() },
            sharedCoverExists: { MacWidgetPlaybackPublisher.sharedCoverExists(named: $0) },
            writeCover: { song, fileName, size, keepsWholeCover, fallbackData in
                MacWidgetPlaybackPublisher.writeCover(
                    song: song,
                    fileName: fileName,
                    size: size,
                    keepsWholeCover: keepsWholeCover,
                    fallbackData: fallbackData
                )
            },
            removeSharedCover: { MacWidgetPlaybackPublisher.removeSharedCover(named: $0) },
            clearSharedAlbumCovers: { MacWidgetPlaybackPublisher.clearSharedAlbumCovers() },
            clearSharedCovers: { MacWidgetPlaybackPublisher.clearSharedCovers() },
            reloadAllTimelines: { WidgetCenter.shared.reloadAllTimelines() },
            logReceipts: { WidgetRenderDiagnostics.logReceipts() },
            prefersFullBleedArtwork: {
                PlayerAppearancePreferences.artworkStyle(
                    rawValue: UserDefaults.standard.string(forKey: PlayerAppearancePreferences.artworkStyleKey) ?? ""
                ).bleeds
            },
            publishFullBleedArtworkStyle: { fullBleed in
                WidgetPlayerArtworkStyleStore.publish(fullBleed: fullBleed)
            }
        )
    }

    struct PublicationContext: Sendable {
        let lastCoverKey: String?
        let lastTimelineSignature: String?
        let albumCoverContents: [String: String]
        var appleMusicArtwork: Data? = nil
        var disabledClearState: DisabledClearState? = nil
        var hasInstalledWidgets: Bool = true
    }

    struct PublicationResult: Sendable {
        let lastCoverKey: String?
        let lastTimelineSignature: String?
        let albumCoverContents: [String: String]
        var needsAppleMusicArtwork = false
        var disabledClearState: DisabledClearState? = nil
        var publishedCoverImageName: String? = nil
    }

    private var pending: MacWidgetPlaybackPublishRequest?
    private var latestRequest: MacWidgetPlaybackPublishRequest?
    private var workerTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var artworkIdentity: String?
    private var artworkGeneration: UInt = 0
    private var appleMusicArtwork: Data?
    private var nextArtworkAttempt = Date.distantPast
    /// 这首歌取官方封面已经失败了几次；换歌清零。
    private var artworkFailures = 0
    /// 取不到时定好的下一次重取。以前要等下一次播放状态变化才会再试。
    private var artworkRetryTask: Task<Void, Never>?
    private var lastCoverKey: String?
    private var lastTimelineSignature: String?
    /// 同 iOS 的 `widgetAlbumCoverContents`。
    private var albumCoverContents: [String: String] = [:]
    private var disabledClearState: DisabledClearState?
    private var cachedInstalledWidgets: (value: Bool, checkedAt: Date)?
    private weak var lyricsPublisher: MacWidgetLyricsPublisher?
    private let publication: @Sendable (MacWidgetPlaybackPublishRequest, PublicationContext) -> PublicationResult
    private let loadArtwork: @Sendable (Song) async -> Data?
    private let hasInstalledWidgetsProvider: (@Sendable () async -> Bool)?

    init(
        publication: @escaping @Sendable (MacWidgetPlaybackPublishRequest, PublicationContext) -> PublicationResult = {
            MacWidgetPlaybackPublisher.publish($0, context: $1)
        },
        loadArtwork: @escaping @Sendable (Song) async -> Data? = { song in
            await MacWidgetPlaybackPublisher.appleMusicArtworkData(for: song)
        },
        hasInstalledWidgets: (@Sendable () async -> Bool)? = nil
    ) {
        self.publication = publication
        self.loadArtwork = loadArtwork
        self.hasInstalledWidgetsProvider = hasInstalledWidgets
    }

    nonisolated static func queryHasInstalledWidgets() async -> Bool {
        guard let configurations = try? await WidgetCenter.shared.currentConfigurations() else {
            return true
        }
        return !configurations.isEmpty
    }

    @MainActor
    static func appleMusicArtworkData(for song: Song) async -> Data? {
        guard let image = await AppleMusicSongArtwork.image(for: song, pixelSize: 600, mirrorsIntoSongCache: false) else {
            return nil
        }
        return compressedJPEGData(from: image)
    }

    nonisolated static func compressedJPEGData(from image: NSImage, quality: Double = 0.85) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return PlayerBackdropImaging.jpegData(cgImage, quality: quality)
    }

    @MainActor private static var sequenceCounter: UInt64 = 0

    /// 发布请求在主线程上编号。几个请求各自 `Task { await enqueue }` 进来，先后不保证，
    /// 晚到的旧请求（上一首歌）不能把新的盖掉。
    @MainActor
    static func nextSequence() -> UInt64 {
        sequenceCounter &+= 1
        return sequenceCounter
    }

    func enqueue(
        _ request: MacWidgetPlaybackPublishRequest,
        lyricsPublisher: MacWidgetLyricsPublisher? = nil
    ) {
        if let lyricsPublisher {
            self.lyricsPublisher = lyricsPublisher
        }
        guard WidgetCoverPublishPolicy.accepts(sequence: request.sequence, after: latestRequest?.sequence) else {
            pdiag("[WidgetCover] drop stale request seq=\(request.sequence) latest=\(latestRequest?.sequence ?? 0)")
            return
        }
        let identity = request.currentSong.map { "\($0.sourceID)|\($0.id)|\($0.filePath)|\($0.coverArtFileName ?? "")" }
        if artworkIdentity != identity {
            artworkTask?.cancel()
            artworkTask = nil
            artworkRetryTask?.cancel()
            artworkRetryTask = nil
            artworkGeneration &+= 1
            artworkIdentity = identity
            appleMusicArtwork = nil
            nextArtworkAttempt = .distantPast
            artworkFailures = 0
            cachedInstalledWidgets = nil
        }
        latestRequest = request
        pending = request
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func resolveHasInstalledWidgets() async -> Bool {
        guard let provider = hasInstalledWidgetsProvider else { return true }
        let now = Date()
        if let cached = cachedInstalledWidgets, now.timeIntervalSince(cached.checkedAt) < 15 {
            return cached.value
        }
        let installed = await provider()
        cachedInstalledWidgets = (installed, now)
        return installed
    }

    private func drain() async {
        while let request = pending {
            pending = nil
            let hasWidgets = await resolveHasInstalledWidgets()
            let context = PublicationContext(
                lastCoverKey: lastCoverKey,
                lastTimelineSignature: lastTimelineSignature,
                albumCoverContents: albumCoverContents,
                appleMusicArtwork: appleMusicArtwork,
                disabledClearState: disabledClearState,
                hasInstalledWidgets: hasWidgets
            )
            let publication = self.publication
            let result = await Task.detached(priority: .utility) {
                publication(request, context)
            }.value
            lastCoverKey = result.lastCoverKey
            lastTimelineSignature = result.lastTimelineSignature
            albumCoverContents = result.albumCoverContents
            disabledClearState = result.disabledClearState
            if let songID = request.currentSong?.id, let lyricsPublisher {
                let resolvedCover = result.publishedCoverImageName
                await MainActor.run {
                    lyricsPublisher.synchronizeCoverImageName(resolvedCover, forSongID: songID)
                }
            }
            if hasWidgets, result.needsAppleMusicArtwork, pending == nil,
               artworkTask == nil, appleMusicArtwork == nil,
               WidgetCoverPublishPolicy.retryDelay(afterFailures: artworkFailures) != nil,
               Date().timeIntervalSinceReferenceDate >= nextArtworkAttempt.timeIntervalSinceReferenceDate,
               let song = request.currentSong {
                let generation = artworkGeneration
                let loadArtwork = self.loadArtwork
                // 取的过程中别再起第二个；失败后的间隔由 `artworkLoaded` 按次数定。
                nextArtworkAttempt = Date().addingTimeInterval(30)
                pdiag("[WidgetCover] apple music artwork attempt=\(artworkFailures + 1) song=\(song.id)")
                artworkTask = Task { [weak self] in
                    let data = await loadArtwork(song)
                    await self?.artworkLoaded(data, generation: generation)
                }
            }
        }
        workerTask = nil
    }

    private func artworkLoaded(_ data: Data?, generation: UInt) {
        guard generation == artworkGeneration else { return }
        artworkTask = nil
        guard let data else {
            // 以前取不到就只能等下一次播放状态变化；整首歌没有别的变化时小组件一直没有封面。
            artworkFailures += 1
            guard let delay = WidgetCoverPublishPolicy.retryDelay(afterFailures: artworkFailures) else {
                pdiag("[WidgetCover] apple music artwork gave up failures=\(artworkFailures)")
                return
            }
            pdiag("[WidgetCover] apple music artwork failed failures=\(artworkFailures) retryIn=\(Int(delay))s")
            nextArtworkAttempt = Date().addingTimeInterval(delay)
            artworkRetryTask?.cancel()
            artworkRetryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.retryArtwork(generation: generation)
            }
            return
        }
        guard let request = latestRequest else { return }
        pdiag("[WidgetCover] apple music artwork loaded bytes=\(data.count)")
        appleMusicArtwork = data
        lastCoverKey = nil
        enqueue(request)
    }

    private func retryArtwork(generation: UInt) {
        artworkRetryTask = nil
        guard generation == artworkGeneration, appleMusicArtwork == nil,
              let request = latestRequest else { return }
        // 重发一次同一份快照：封面还没写成，发布时会再要一次官方封面。
        pending = request
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            await self?.drain()
        }
    }

    func waitForPendingPublication() async {
        await workerTask?.value
    }

    nonisolated static func publish(
        _ request: MacWidgetPlaybackPublishRequest,
        context: PublicationContext,
        dependencies: PublicationDependencies = .live
    ) -> PublicationResult {
        let syncEnabled = dependencies.syncEnabled()
        let nowPlayingEnabled = dependencies.widgetEnabled(PrimuseConstants.widgetNowPlayingEnabledKey)
        guard syncEnabled, nowPlayingEnabled else {
            let recentAlbumsEnabled = syncEnabled
                && dependencies.sharedDataScope().includesCover
                && dependencies.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey)
            let targetState: DisabledClearState = syncEnabled
                ? .nowPlayingOnly(clearedRecentAlbums: !recentAlbumsEnabled)
                : .syncDisabled
            let remainingAlbumCovers = (!syncEnabled || !recentAlbumsEnabled) ? [:] : context.albumCoverContents
            if context.disabledClearState == targetState {
                return PublicationResult(
                    lastCoverKey: nil,
                    lastTimelineSignature: nil,
                    albumCoverContents: remainingAlbumCovers,
                    disabledClearState: targetState
                )
            }
            let hadPlaybackState = dependencies.hasStoredPlaybackState()
            if hadPlaybackState {
                dependencies.clearPlaybackState()
            }
            var didChange = hadPlaybackState
                || context.lastTimelineSignature != nil
                || context.lastCoverKey != nil
            if !syncEnabled {
                let coversRemoved = dependencies.clearSharedCovers()
                let recentCleared = dependencies.clearRecentAlbums()
                didChange = didChange || coversRemoved || recentCleared
            } else {
                let mainCoverRemoved = dependencies.removeSharedCover("widget_cover.png")
                didChange = didChange || mainCoverRemoved
                if !recentAlbumsEnabled {
                    let albumCoversRemoved = dependencies.clearSharedAlbumCovers()
                    let recentCleared = dependencies.clearRecentAlbums()
                    didChange = didChange || albumCoversRemoved || recentCleared
                }
            }
            if didChange {
                dependencies.reloadAllTimelines()
            }
            return PublicationResult(
                lastCoverKey: nil,
                lastTimelineSignature: nil,
                albumCoverContents: remainingAlbumCovers,
                disabledClearState: targetState
            )
        }

        let scope = dependencies.sharedDataScope()
        let fullBleedArtwork = dependencies.prefersFullBleedArtwork()
        let artworkStyleChanged = dependencies.publishFullBleedArtworkStyle(fullBleedArtwork)
        let coverPixelSize = fullBleedArtwork ? 600 : 300
        let recentAlbumsEnabled = scope.includesCover
            && dependencies.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey)
        var coverName: String?
        var recentAlbumsChanged = false
        var nextCoverKey = context.lastCoverKey
        var albumCoverContents = context.albumCoverContents
        var needsAppleMusicArtwork = false

        if !scope.includesCover {
            if context.lastCoverKey != nil || !albumCoverContents.isEmpty || context.lastTimelineSignature == nil {
                _ = dependencies.clearSharedCovers()
            }
            nextCoverKey = nil
            albumCoverContents = [:]
            if dependencies.clearRecentAlbums() {
                recentAlbumsChanged = true
            }
        } else if !context.hasInstalledWidgets {
            // Skip ImageIO cover encoding and network artwork lookups while zero widgets are installed.
            nextCoverKey = nil
            coverName = nil
        } else if let song = request.currentSong {
            let sharedCoverName = "widget_cover.png"
            // 有声内容在小组件里画成书封（整张封面垫模糊底），和 iOS 同一个判断。
            let keepsWholeCover = request.spokenWord != nil && request.playbackKind != .liveRadio
            let coverContent = WidgetBookCoverRenderer.coverContent(for: song)
                ?? (context.appleMusicArtwork == nil ? nil : "appleMusic:\(song.filePath)")
            let coverKey = WidgetBookCoverRenderer.coverKey(
                songID: song.id,
                keepsWholeCover: keepsWholeCover,
                coverContent: coverContent
            ) + "\u{1F}\(coverPixelSize)"
            let needsRefresh = coverKey != context.lastCoverKey
                || !dependencies.sharedCoverExists(sharedCoverName)

            if needsRefresh {
                if dependencies.writeCover(song, sharedCoverName, coverPixelSize, keepsWholeCover, context.appleMusicArtwork) {
                    coverName = sharedCoverName
                    nextCoverKey = coverKey
                } else {
                    _ = dependencies.removeSharedCover(sharedCoverName)
                    nextCoverKey = nil
                    needsAppleMusicArtwork = song.sourceID == AppleMusicLibraryService.systemSourceID
                }
                pdiag("[WidgetCover] write song=\(song.id) size=\(coverPixelSize) content=\(coverContent ?? "-") ok=\(nextCoverKey != nil) appleMusic=\(context.appleMusicArtwork != nil)")

                if recentAlbumsEnabled,
                   let albumEntry = makeRecentAlbumEntry(
                    for: song,
                    bookTitle: request.names.flatMap { $0.isPodcast ? nil : $0.title },
                    artistName: request.artistDisplayName,
                    listeningSpace: request.listeningSpace
                   ) {
                    if let albumCoverName = albumEntry.coverImageName,
                       !dependencies.sharedCoverExists(albumCoverName)
                        || albumCoverContents[albumEntry.id] != coverContent,
                       dependencies.writeCover(song, albumCoverName, 200, false, context.appleMusicArtwork) {
                        albumCoverContents[albumEntry.id] = coverContent
                    }
                    if dependencies.recordRecentAlbum(albumEntry) {
                        recentAlbumsChanged = true
                    }
                }
            } else {
                coverName = sharedCoverName
            }

            if !recentAlbumsEnabled, dependencies.clearRecentAlbums() {
                recentAlbumsChanged = true
            }
        } else {
            nextCoverKey = nil
            if !recentAlbumsEnabled, dependencies.clearRecentAlbums() {
                recentAlbumsChanged = true
            }
        }

        let state = PlaybackState(
            currentSongID: request.currentSong?.id,
            songTitle: request.names?.itemTitle ?? request.currentSong?.title,
            artistName: request.names?.author ?? request.artistDisplayName,
            albumTitle: request.names.flatMap { $0.isPodcast ? nil : $0.title } ?? request.currentSong?.albumTitle,
            fileFormat: request.currentSong.map { $0.codecFormat.displayName },
            coverImageName: coverName,
            isPlaying: request.isPlaying,
            currentTime: scope.includesProgress ? request.currentTime : 0,
            duration: scope.includesProgress ? request.duration : 0,
            queueSongIDs: request.queueSongIDs,
            playbackKind: request.playbackKind,
            radioStationID: request.radioStationID,
            repeatMode: request.repeatMode,
            isLiked: request.isLiked,
            updatedAt: request.sampledAt,
            spokenWord: request.spokenWord.map { info in
                // Book progress is progress: it goes with the scope that
                // withholds the play head.
                var info = info
                if !scope.includesProgress {
                    info.bookFraction = nil
                    info.bookRemaining = nil
                }
                return info
            },
            playbackRate: request.playbackRate
        )
        _ = dependencies.savePlaybackState(state)

        let signature = AudioPlayerService.widgetTimelineSignature(for: state) + "|" + (nextCoverKey ?? "")
        if context.hasInstalledWidgets,
           (recentAlbumsChanged || artworkStyleChanged || signature != context.lastTimelineSignature) {
            dependencies.reloadAllTimelines()
            pdiag("[WidgetCover] reload seq=\(request.sequence) song=\(request.currentSong?.id ?? "-") cover=\(coverName ?? "-") playing=\(request.isPlaying)")
        }
        dependencies.logReceipts()
        return PublicationResult(
            lastCoverKey: nextCoverKey,
            lastTimelineSignature: context.hasInstalledWidgets ? signature : context.lastTimelineSignature,
            albumCoverContents: albumCoverContents,
            needsAppleMusicArtwork: needsAppleMusicArtwork,
            disabledClearState: nil,
            publishedCoverImageName: coverName
        )
    }

    private nonisolated static func writeCover(
        song: Song,
        fileName: String,
        size: Int = 300,
        keepsWholeCover: Bool = false,
        fallbackData: Data? = nil
    ) -> Bool {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return false }

        let store = MetadataAssetStore.shared
        let coverData = store.displayCoverData(songID: song.id, reference: song.coverArtFileName, sourceID: song.sourceID) ?? fallbackData
        guard let coverData,
              let jpeg = squareJPEG(from: coverData, size: size, keepsWholeCover: keepsWholeCover) else {
            return false
        }

        do {
            try RecentAlbumsStore.writeAtomically(
                jpeg,
                to: containerURL.appendingPathComponent(fileName)
            )
            return true
        } catch {
            return false
        }
    }

    /// ImageIO/CoreGraphics are safe for background thumbnail work; route through
    /// `WidgetPlaybackCoverCache` so repeated publishes reuse prewarmed JPEGs.
    nonisolated static func squareJPEG(from data: Data, size: Int, keepsWholeCover: Bool) -> Data? {
        guard !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else { return nil }
        return WidgetPlaybackCoverCache.shared.jpeg(
            from: data,
            pixelSize: size,
            keepsWholeCover: keepsWholeCover
        )
    }

    private nonisolated static func sharedCoverExists(named fileName: String) -> Bool {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return false }
        return FileManager.default.fileExists(
            atPath: containerURL.appendingPathComponent(fileName).path
        )
    }

    @discardableResult
    private nonisolated static func removeSharedCover(named fileName: String) -> Bool {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return false }
        let url = containerURL.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    @discardableResult
    private nonisolated static func clearSharedAlbumCovers() -> Bool {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return false }
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: nil
        ) else { return false }
        var removed = false
        for url in entries where url.lastPathComponent.hasPrefix("widget_album_") {
            if (try? fileManager.removeItem(at: url)) != nil {
                removed = true
            }
        }
        return removed
    }

    @discardableResult
    private nonisolated static func clearSharedCovers() -> Bool {
        let removedMain = removeSharedCover(named: "widget_cover.png")
        let removedAlbums = clearSharedAlbumCovers()
        return removedMain || removedAlbums
    }

    private nonisolated static func makeRecentAlbumEntry(
        for song: Song,
        bookTitle: String?,
        artistName: String?,
        listeningSpace: ListeningSpace?
    ) -> RecentAlbumEntry? {
        guard let title = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        let artist = artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseKey = song.albumID ?? "\(song.sourceID)|\(title.lowercased())|\(artist.lowercased())"
        let digest = SHA256.hash(data: Data(baseKey.utf8))
        let key = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return RecentAlbumEntry(
            id: key,
            title: bookTitle ?? title,
            artistName: artist,
            coverImageName: "widget_album_\(key).jpg",
            albumID: song.albumID,
            songID: song.id,
            listeningSpace: listeningSpace == .radio ? nil : listeningSpace
        )
    }
}
#endif
