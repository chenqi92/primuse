import AVFoundation
import Combine
import CryptoKit
import Foundation
import ImageIO
import MediaPlayer
import PrimuseKit
import SFBAudioEngine
#if os(iOS)
import CarPlay
import UIKit
import WidgetKit
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
import WidgetKit
#endif

#if os(iOS)
extension Notification.Name {
    static let primuseCarPlaySceneDidConnect = Notification.Name("primuse.carPlaySceneDidConnect")
    static let primuseCarPlaySceneDidDisconnect = Notification.Name("primuse.carPlaySceneDidDisconnect")
    /// 小组件叫了一声要歌词(达尔文通知转到主线程,见 `observeWidgetLyricsDemand`)。
    static let primuseWidgetLyricsDemand = Notification.Name("primuse.widgetLyricsDemand")
}
#endif

/// Mutable counter that can be captured by @Sendable closures (e.g. Timer callbacks wrapped in Task).
final class StepCounter: @unchecked Sendable {
    var value = 0
}

/// Sendable wrapper for AsyncThrowingStream.Iterator to safely transfer across isolation boundaries.
///
/// **Safety contract:** The iterator is accessed sequentially — never concurrently:
/// 1. Created on MainActor in one of the `play*` methods.
/// 2. First buffer awaited on MainActor (still single-threaded).
/// 3. Ownership is then transferred exclusively to a single `decodingTask` via capture.
/// 4. No other code path calls `next()` on the same instance.
///
/// If this invariant changes (e.g. multiple consumers), replace `@unchecked Sendable`
/// with an actor wrapper or protect `iterator` with `os_unfair_lock`.
final class BufferIteratorBox: @unchecked Sendable {
    private var iterator: AudioBufferStream.AsyncIterator

    init(_ iterator: AudioBufferStream.AsyncIterator) {
        self.iterator = iterator
    }

    func next() async throws -> AVAudioPCMBuffer? {
        try await iterator.next()
    }
}

/// Result carrier used by the first-buffer timeout task group.
private struct PCMBufferBox: @unchecked Sendable {
    let value: AVAudioPCMBuffer?
}

/// Mutable handoff state for one gapless boundary. The audio scheduling
/// callback and decoder task both touch it, but all mutations are routed
/// back through `AudioPlayerService` on MainActor.
final class GaplessTransitionState: @unchecked Sendable {
    let queueGeneration: Int
    let advanceTicket: PlaybackAdvanceTicket
    var prepared: GaplessPreparedTrack?
    var bufferGate: DecodedBufferGate?
    var didBoundaryFire = false
    /// Signalled once this boundary reaches a terminal state, so the follow-up
    /// preparation can wait instead of polling for the rest of the track.
    let settlement = PlaybackScheduleSettlement()
    var shouldCancelPreparation = false {
        didSet { if shouldCancelPreparation { settle() } }
    }
    var isFullyScheduled = false {
        didSet { if isFullyScheduled { settle() } }
    }
    var didFail = false {
        didSet { if didFail { settle() } }
    }
    var boundary: PlaybackTimelineTracker.BoundaryToken?
    /// The closing silence on the node when this transition's final buffer was
    /// scheduled. A sample-rate handoff starts the switch inside it.
    var trailingSilence: (endFrame: Int64, silentFrames: Int64)?
    /// Set when a gapless boundary activates the track this preparation
    /// scheduled. The loop then keeps decoding the *current* track, so
    /// traversal edits must no longer treat it as a successor preparation.
    var isFeedingCurrentTrack = false

    init(queueGeneration: Int, advanceTicket: PlaybackAdvanceTicket) {
        self.queueGeneration = queueGeneration
        self.advanceTicket = advanceTicket
    }

    /// 类型本身不带 actor 隔离, 而 settlement 是 MainActor 的; 这里跳一次
    /// MainActor 再落闩。settle 幂等, 等待方唤醒后还会重查所有 guard,
    /// 所以晚一个 hop 不影响正确性。
    private func settle() {
        Task { @MainActor [settlement] in
            settlement.settle()
        }
    }
}

struct GaplessPreparedTrack: @unchecked Sendable {
    let queueEntryID: UUID
    let song: Song
    let url: URL
    let decoderKind: AudioPlayerService.DecoderKind
    let followingTransition: GaplessTransitionState
    /// True when the successor's samples already carry its ReplayGain
    /// relative to the shared node volume, so activation must leave the node
    /// volume alone.
    let carriesProgramGain: Bool
    /// The successor's rate as the output pipeline will read it (an offline
    /// compact copy reports its own), so the boundary judges the same plan.
    let sourceSampleRate: Double?
    /// Set when the successor waits in memory for a device sample-rate switch
    /// instead of sitting behind the final buffer on the node.
    let sampleRateHandoff: SampleRateHandoffPreparation?

    var hasScheduledBuffers: Bool {
        sampleRateHandoff.map(\.isActivated) ?? true
    }
}

/// The start of the next song, decoded at the rate the device is about to
/// switch to and held in memory until the switch is done. The preparation
/// loop waits on it; the boundary schedules the held audio on the rebuilt
/// graph and then lets the loop carry on decoding. Mutated on the main actor
/// only, like `GaplessTransitionState`.
final class SampleRateHandoffPreparation: @unchecked Sendable {
    let format: AVAudioFormat
    private(set) var heldBuffers: [AVAudioPCMBuffer] = []
    private(set) var heldDuration: TimeInterval = 0
    private(set) var heldBytes = 0
    /// Set once the boundary has put the held audio on the rebuilt graph.
    private(set) var isActivated = false
    private var outcome: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    init(format: AVAudioFormat) {
        self.format = format
    }

    var prerollIsComplete: Bool {
        SampleRateHandoffTimingPolicy.prerollIsComplete(
            heldDuration: heldDuration,
            heldBytes: heldBytes,
            heldBufferCount: heldBuffers.count
        )
    }

    @MainActor
    func hold(_ buffer: AVAudioPCMBuffer, duration: TimeInterval, byteCount: Int) {
        guard outcome == nil else { return }
        heldBuffers.append(buffer)
        heldDuration += duration
        heldBytes += byteCount
    }

    @MainActor
    func takeHeldBuffers() -> [AVAudioPCMBuffer] {
        let buffers = heldBuffers
        heldBuffers = []
        heldDuration = 0
        heldBytes = 0
        return buffers
    }

    /// Suspends the preparation loop until the boundary activates (true) or
    /// drops (false) this handoff. Cancelling the waiting task drops it.
    @MainActor
    func waitForActivation() async -> Bool {
        if let outcome { return outcome }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let outcome {
                    continuation.resume(returning: outcome)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(false) }
        }
    }

    @MainActor
    func activate() {
        isActivated = true
        finish(true)
    }

    @MainActor
    func cancel() {
        finish(false)
    }

    @MainActor
    private func finish(_ value: Bool) {
        guard outcome == nil else { return }
        outcome = value
        if !value {
            heldBuffers.removeAll()
            heldDuration = 0
            heldBytes = 0
        }
        waiter?.resume(returning: value)
        waiter = nil
    }
}

/// One slot in the play queue. Wraps a `Song` with a per-slot UUID so
/// the queue can hold the same song multiple times without ID
/// collisions in SwiftUI ForEach. The id stays put across metadata
/// backfill (`syncSongMetadata` only mutates `song`), so list rows
/// don't lose their identity when the embedded song's tags get
/// rewritten by a later scan.
struct QueueEntry: Sendable, Identifiable {
    let id: UUID
    var song: Song

    init(song: Song, id: UUID = UUID()) {
        self.id = id
        self.song = song
    }
}

#if os(iOS)
/// Compact WatchConnectivity queue projection bounded to the Watch payload budget prefix.
struct WatchQueueDigestSnapshot: Sendable {
    // crash-pattern: allow song-id-collection-property prefix of active queue song IDs bounded by WatchConnectivity payload budget
    let songIDs: [String]
    let titles: [String]
    let artists: [String]
    let totalCount: Int
    let digest: Int
    let estimatedPayloadBytes: Int

    var isTruncated: Bool { songIDs.count < totalCount }
}
#endif

struct PreparedPlaybackSessionRestore: Sendable {
    let plan: PlaybackSessionRestorationPlan
    let entries: [QueueEntry]
    let continuation: QueueContinuation?
    let reshapedLegacyQueue: Bool
    let loadFinishedAt: TimeInterval
    let planFinishedAt: TimeInterval
    let lookupFinishedAt: TimeInterval
    var radioStation: RadioStation? = nil
    var radioStationOrder: [RadioStation] = []
}

/// One visible occurrence of a queue slot. Repeat-all may show the same slot in
/// both the current and next shuffle rounds, so the presentation identity also
/// carries a round offset instead of reusing `QueueEntry.id` by itself.
struct QueuePresentationEntry: Sendable, Identifiable {
    struct ID: Hashable, Sendable {
        let queueEntryID: UUID
        let roundOffset: Int
    }

    let id: ID
    let entry: QueueEntry

    init(entry: QueueEntry, roundOffset: Int) {
        self.id = ID(queueEntryID: entry.id, roundOffset: roundOffset)
        self.entry = entry
    }
}

#if os(macOS)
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
}

/// Serial, latest-wins widget publisher for macOS.
///
/// The detached worker owns every potentially blocking App Group operation.
/// While it is running, new progress events replace `pending` instead of
/// spawning more writers. If macOS stalls one filesystem call, the player UI
/// remains responsive and the pending memory footprint stays bounded to one
/// snapshot.
actor MacWidgetPlaybackPublisher {
    static let shared = MacWidgetPlaybackPublisher()

    struct PublicationContext: Sendable {
        let lastCoverKey: String?
        let lastTimelineSignature: String?
        let albumCoverContents: [String: String]
        var appleMusicArtwork: Data? = nil
    }

    struct PublicationResult: Sendable {
        let lastCoverKey: String?
        let lastTimelineSignature: String?
        let albumCoverContents: [String: String]
        var needsAppleMusicArtwork = false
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
    private let publication: @Sendable (MacWidgetPlaybackPublishRequest, PublicationContext) -> PublicationResult
    private let loadArtwork: @Sendable (Song) async -> Data?

    init(
        publication: @escaping @Sendable (MacWidgetPlaybackPublishRequest, PublicationContext) -> PublicationResult = {
            MacWidgetPlaybackPublisher.publish($0, context: $1)
        },
        loadArtwork: @escaping @Sendable (Song) async -> Data? = { song in
            await MacWidgetPlaybackPublisher.appleMusicArtworkData(for: song)
        }
    ) {
        self.publication = publication
        self.loadArtwork = loadArtwork
    }

    @MainActor
    private static func appleMusicArtworkData(for song: Song) async -> Data? {
        await AppleMusicSongArtwork.image(for: song, pixelSize: 600, mirrorsIntoSongCache: false)?.tiffRepresentation
    }

    @MainActor private static var sequenceCounter: UInt64 = 0

    /// 发布请求在主线程上编号。几个请求各自 `Task { await enqueue }` 进来，先后不保证，
    /// 晚到的旧请求（上一首歌）不能把新的盖掉。
    @MainActor
    static func nextSequence() -> UInt64 {
        sequenceCounter &+= 1
        return sequenceCounter
    }

    func enqueue(_ request: MacWidgetPlaybackPublishRequest) {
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
        }
        latestRequest = request
        pending = request
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while let request = pending {
            pending = nil
            let context = PublicationContext(
                lastCoverKey: lastCoverKey,
                lastTimelineSignature: lastTimelineSignature,
                albumCoverContents: albumCoverContents,
                appleMusicArtwork: appleMusicArtwork
            )
            let publication = self.publication
            let result = await Task.detached(priority: .utility) {
                publication(request, context)
            }.value
            lastCoverKey = result.lastCoverKey
            lastTimelineSignature = result.lastTimelineSignature
            albumCoverContents = result.albumCoverContents
            if result.needsAppleMusicArtwork, pending == nil,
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
        context: PublicationContext
    ) -> PublicationResult {
        guard WidgetSettings.syncEnabled(),
              WidgetSettings.widgetEnabled(PrimuseConstants.widgetNowPlayingEnabledKey) else {
            PlaybackState.clear()
            WidgetCenter.shared.reloadAllTimelines()
            return PublicationResult(
                lastCoverKey: nil,
                lastTimelineSignature: nil,
                albumCoverContents: context.albumCoverContents
            )
        }

        let scope = WidgetSettings.sharedDataScope()
        let recentAlbumsEnabled = scope.includesCover
            && WidgetSettings.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey)
        var coverName: String?
        var recentAlbumsChanged = false
        var nextCoverKey = context.lastCoverKey
        var albumCoverContents = context.albumCoverContents
        var needsAppleMusicArtwork = false

        if !scope.includesCover {
            clearSharedCovers()
            nextCoverKey = nil
            if WidgetSettings.widgetEnabled(PrimuseConstants.widgetRecentAlbumsEnabledKey),
               !RecentAlbumsStore.load().isEmpty {
                RecentAlbumsStore.clear()
                recentAlbumsChanged = true
            }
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
            )
            let needsRefresh = coverKey != context.lastCoverKey
                || !sharedCoverExists(named: sharedCoverName)

            if needsRefresh {
                if writeCover(song: song, fileName: sharedCoverName, keepsWholeCover: keepsWholeCover,
                              fallbackData: context.appleMusicArtwork) {
                    coverName = sharedCoverName
                    nextCoverKey = coverKey
                } else {
                    removeSharedCover(named: sharedCoverName)
                    nextCoverKey = nil
                    needsAppleMusicArtwork = song.sourceID == AppleMusicLibraryService.systemSourceID
                }
                pdiag("[WidgetCover] write song=\(song.id) content=\(coverContent ?? "-") ok=\(nextCoverKey != nil) appleMusic=\(context.appleMusicArtwork != nil)")

                if recentAlbumsEnabled,
                   let albumEntry = makeRecentAlbumEntry(
                    for: song,
                    artistName: request.artistDisplayName,
                    listeningSpace: request.listeningSpace
                   ) {
                    if let albumCoverName = albumEntry.coverImageName,
                       !sharedCoverExists(named: albumCoverName)
                        || albumCoverContents[albumEntry.id] != coverContent,
                       writeCover(song: song, fileName: albumCoverName, size: 200,
                                  fallbackData: context.appleMusicArtwork) {
                        albumCoverContents[albumEntry.id] = coverContent
                    }
                    RecentAlbumsStore.record(albumEntry)
                    recentAlbumsChanged = true
                }
            } else {
                coverName = sharedCoverName
            }

            if !recentAlbumsEnabled {
                RecentAlbumsStore.clear()
                recentAlbumsChanged = true
            }
        } else {
            nextCoverKey = nil
        }

        let state = PlaybackState(
            currentSongID: request.currentSong?.id,
            songTitle: request.currentSong?.title,
            artistName: request.artistDisplayName,
            albumTitle: request.currentSong?.albumTitle,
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
            }
        )
        state.save()

        let signature = AudioPlayerService.widgetTimelineSignature(for: state) + "|" + (nextCoverKey ?? "")
        if recentAlbumsChanged || signature != context.lastTimelineSignature {
            WidgetCenter.shared.reloadAllTimelines()
            pdiag("[WidgetCover] reload seq=\(request.sequence) song=\(request.currentSong?.id ?? "-") cover=\(coverName ?? "-") playing=\(request.isPlaying)")
        }
        WidgetRenderDiagnostics.logReceipts()
        return PublicationResult(
            lastCoverKey: nextCoverKey,
            lastTimelineSignature: signature,
            albumCoverContents: albumCoverContents,
            needsAppleMusicArtwork: needsAppleMusicArtwork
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
        let coverData = store.displayCoverData(songID: song.id, reference: song.coverArtFileName) ?? fallbackData
        guard let coverData,
              let jpeg = squareJPEG(from: coverData, size: size, keepsWholeCover: keepsWholeCover) else {
            return false
        }

        do {
            try jpeg.write(
                to: containerURL.appendingPathComponent(fileName),
                options: .atomic
            )
            return true
        } catch {
            return false
        }
    }

    /// ImageIO/CoreGraphics are safe for background thumbnail work; using
    /// NSImage drawing here would bring AppKit's main-thread assumptions back
    /// into the detached publisher.
    private nonisolated static func squareJPEG(from data: Data, size: Int, keepsWholeCover: Bool) -> Data? {
        guard !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else { return nil }
        return WidgetBookCoverRenderer.squareJPEG(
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

    private nonisolated static func removeSharedCover(named fileName: String) {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return }
        try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(fileName))
    }

    private nonisolated static func clearSharedCovers() {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return }
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: containerURL.appendingPathComponent("widget_cover.png"))
        guard let entries = try? fileManager.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix("widget_album_") {
            try? fileManager.removeItem(at: url)
        }
    }

    private nonisolated static func makeRecentAlbumEntry(
        for song: Song,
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
            title: title,
            artistName: artist,
            coverImageName: "widget_album_\(key).jpg",
            albumID: song.albumID,
            songID: song.id,
            listeningSpace: listeningSpace == .radio ? nil : listeningSpace
        )
    }
}
#endif

@MainActor
@Observable
final class AudioPlayerService {
    let audioEngine: AudioEngine
    let equalizerService: EqualizerService
    let audioEffectsService: AudioEffectsService
    let musicHapticsEngine: MusicHapticsEngine
    let sourceManager: SourceManager?
    #if os(macOS)
    @ObservationIgnored var widgetLyricsPublisher: MacWidgetLyricsPublisher?
    #endif
    let library: MusicLibrary?
    @ObservationIgnored private weak var playbackMetadataBackfill: MetadataBackfillService?
    @ObservationIgnored var playbackMetadataSourceType: ((String) -> MusicSourceType?)?
    /// 系统音乐库里没订阅放不了的歌(只在云端、带版权保护)。由 AppServices 接上 Apple Music 资料库。
    @ObservationIgnored var appleMusicPlaybackRestrictionProvider: ((Song) -> AppleMusicPlaybackRestriction?)?
    @ObservationIgnored private var playbackMetadataTask: Task<Void, Never>?
    @ObservationIgnored private var playbackFLACArtworkTask: Task<Void, Never>?
    @ObservationIgnored private var playbackFLACArtworkIdentity: PlaybackMetadataIdentity?
    @ObservationIgnored private var embeddedMediaInspection: (song: Song, task: Task<Void, Never>)?
    @ObservationIgnored private var playbackMetadataTaskIdentity: PlaybackMetadataIdentity?
    @ObservationIgnored private var playbackMetadataTaskToken: UUID?
    @ObservationIgnored private var playbackMetadataFailureCounts: [PlaybackMetadataIdentity: Int] = [:]
    @ObservationIgnored var artistNameConfiguration: ArtistNameConfiguration
    let playbackSessionStore: PlaybackSessionStore
    let musicSessionMemoryStore: MusicSessionMemoryStore
    var queueIdentity = UUID()
    let queueBookmarkStore: QueueBookmarkStore
    var remembersMusicQueue = false
    /// 快照仍然在主 actor 上采集, 但 JSON 编码与原子写交给这个协调器在后台
    /// 完成。它用递增的 generation 合并请求: 只有最新的状态会落盘, 更新的
    /// 请求会顶掉还没写出去的旧请求, 最终状态永远不会丢。
    @ObservationIgnored let playbackSessionPersistence:
        PlaybackSessionPersistenceCoordinator
    @ObservationIgnored var playbackSessionPersistGeneration: UInt64 = 0
    var playbackSessionRestoreLifecycle = PlaybackSessionRestoreLifecycle()
    var isRestoringPlaybackSession = false

    /// Navigation chrome needs presence, not every track's metadata changes.
    private(set) var hasCurrentSong = false
    var currentSong: Song? {
        didSet {
            let hasSong = currentSong != nil
            if hasCurrentSong != hasSong { hasCurrentSong = hasSong }
            #if os(iOS)
            prepareLyricsForSystemSurfaces(previousSong: oldValue)
            #endif
            playbackMetadataSongDidChange(from: oldValue, to: currentSong)
            if currentSong.map(ReplayGainAnalysisService.supports) != true { cancelReplayGainAnalysis() }
            if oldValue?.id != currentSong?.id {
                embeddedKaraokeFile = nil
                // A-B 是这一首里的一段,换了歌就不再算数。
                if abRepeat != .off { abRepeat = .off }
                retainReplayGainSnapshot(for: currentSong)
                handleSpokenWordItemChange(to: currentSong)
                // A station replaces the current song without touching the
                // queue; keep the music it interrupted.
                rememberMusicSessionIfLeaving(from: oldValue, to: currentSong)
            advanceBookSleepLockIfNeeded()
            advanceSelectedChapterSleepIfNeeded()
            notifyMusicHapticsTrackChanged()
            }
        }
    }
    var isPlaying = false {
        didSet {
            if isPlaying && !isLoading {
                if !oldValue { currentTimeAnchor = Date() }
                schedulePlaybackMetadataReadIfNeeded()
            }
            if isPlaying != oldValue {
                noteSpokenWordPlayingChanged()
                syncMusicHapticsState()
                if sleepTimerEndDate != nil { syncSleepTimerShakeExtender() }
            }
        }
    }
    var playbackKind: PlaybackKind = .track
    var currentRadioStation: RadioStation?
    var radioMetadataTitle: String?
    /// 电台此刻推送的完整元数据(拆好的艺术家/曲名 + 配图地址)。
    /// 播放页要做「正在播放」这类展示时用它，而不是自己再解析一遍文本。
    var radioNowPlaying: RadioLiveMetadata?
    /// 当前曲目的配图。电台给了就用它盖住台标 —— 那是此刻更贴切的画面。
    var radioNowPlayingArtworkURL: String?
    /// 本次收听里出现过的曲目/节目，最新的在最前。电台没有播放列表，
    /// 这条历史就是听众唯一能回看「刚才那首叫什么」的地方。
    var radioTitleHistory: [RadioTitleHistoryEntry] = []
    /// 这条流带的字幕轨。广播电台基本都是空的。
    var radioSubtitleTracks: [RadioSubtitleTrack] = []
    var radioSelectedSubtitleTrackID: String?
    /// 当前该显示的字幕文本。
    var radioSubtitleText: String?
    var radioStreamFormat: RadioStreamFormat = .automatic
    var radioBitRate: Int?
    /// 「歌播完了但 queue 没下一首」的状态 —— Apple Music / Spotify 风格的
    /// "已播完待重播"。currentSong / queue / currentIndex 全保留, 只是
    /// 引擎停了 + currentTime = 0 + isPlaying = false。用户点 play 会从头
    /// 重放当前曲。这个状态存在的意义: 别让 currentSong 变 nil ——
    /// 否则 NowPlayingView / 刮削 sheet / mini player 全是空白屏 (因为
    /// 它们都靠 currentSong 渲染)。
    ///
    /// 触发: handleTrackEnd .off + nextSongInQueue() == nil
    /// 退出: play(song:) / stop() / resume() (resume 会把当前歌重新 play)
    var isAtTrackEnd = false
    /// `currentTimeAnchor` 在 didSet 里自动同步 wall-clock，配合 `interpolatedTime(at:)`
    /// 在 0.5s 引擎采样间隙内做线性外推，让 60Hz 字级歌词动画无抖。
    var currentTime: TimeInterval = 0 {
        didSet {
            currentTimeAnchor = Date()
            handoffCurrentTime = currentTime
            #if os(iOS)
            publishLockScreenLyricsIfNeeded()
            refreshSmallLyricsWidgetOnLineChange()
            #endif
        }
    }
    var duration: TimeInterval = 0
    var isLoading = false {
        didSet {
            if !isLoading && isPlaying {
                if oldValue { currentTimeAnchor = Date() }
                schedulePlaybackMetadataReadIfNeeded()
            }
            if isLoading != oldValue {
                refreshLoadingIndicator()
                syncMusicHapticsState()
            }
        }
    }
    /// Whether transport controls show a spinner (and their disabled look).
    /// Loading has to last long enough to notice first: a local file is
    /// audible within a fraction of a second, and a spinner or a dimmed button
    /// blinking through that reads as a stutter rather than as progress.
    /// Until then the controls show the playing state the request is for.
    private(set) var showsLoadingIndicator = false
    @ObservationIgnored private var loadingIndicatorTask: Task<Void, Never>?
    private(set) var lastPlaybackError: String?
    /// 整个来源暂时放不了(云盘本月下载流量用完)、队列后面还有别的歌能播时,跳过这个来源之前的倒计时。
    /// 界面据此在出错提示上加「取消」「立即跳过」。
    private(set) var pendingSourceSkip: PendingSourceSkip?
    @ObservationIgnored var pendingSourceSkipTask: Task<Void, Never>?
    /// 这一轮已经倒数跳过的来源:同一来源再失败就直接跳,不再每首都倒数。来源恢复后
    /// (`CloudDownloadQuotaState` 清掉)不会再走到这里,所以不必单独清。
    @ObservationIgnored var acknowledgedSkippedSourceIDs: Set<String> = []
    /// 起播前正在把这首歌从 iCloud 云盘下到本机(值是歌曲 id)。界面据此把通用的
    /// 转圈换成「正在从 iCloud 下载」。
    var iCloudDownloadingSongID: String?
    /// 当前 iCloud 下载进度(0...1)，拿不到进度时为 nil。
    var iCloudDownloadProgress: Double?
    /// 设下上面那个值的那一次起播;只有它自己能清掉,换歌后的旧请求不会误清新状态。
    @ObservationIgnored var iCloudDownloadPlayID: UUID?
    /// `currentSong` is published before remote resolution finishes, so it
    /// cannot tell resume whether a local decoder has scheduled any audio.
    @ObservationIgnored var hasPreparedLocalPlayback = false
    private(set) var musicVideoPlayer: AVPlayer?
    private(set) var isMusicVideoModeEnabled = false
    private(set) var isMusicVideoPlaybackActive = false
    private(set) var musicVideoAudioFallbackToken = UUID()
    /// 有声内容里的视频(视频播客单集、当节目听的网盘视频,#365)放画面还是只放声音。本机记着,
    /// 播放页上切;规则见 `SpokenWordVideoPolicy`。
    private(set) var showsSpokenWordVideo = UserDefaults.standard
        .object(forKey: SpokenWordVideoPolicy.preferenceKey) as? Bool ?? SpokenWordVideoPolicy.defaultShowsVideo
    /// 这一条的视频这次没放起来(打不开、断流):先只放声音,换条目或重新切到放画面时再试。
    @ObservationIgnored var spokenWordVideoFailedSongID: String?

    /// Timeline-driven lyric views read this value while rendering, but they
    /// already own their own clocks. Publishing an additional Observation
    /// mutation for every progress sample only creates a second invalidation
    /// wave, so keep the interpolation anchor outside the observable graph.
    @ObservationIgnored private(set) var currentTimeAnchor: Date = Date()

    /// `NSUserActivity` asks for a point-in-time progress snapshot. Reading the
    /// observable `currentTime` from its update closure made the entire now
    /// playing hierarchy (including an open Menu) refresh every 0.5 seconds.
    /// Mirror the value into ignored storage so Handoff can sample it without
    /// becoming a high-frequency UI dependency.
    @ObservationIgnored private var handoffCurrentTime: TimeInterval = 0

    @ObservationIgnored private var systemAudioPlayer: AVPlayer?
    @ObservationIgnored private var systemAudioStreamingLoader: SystemAudioStreamingLoader?
    @ObservationIgnored private(set) var systemAudioUsesNativePodcastStream = false
    @ObservationIgnored var airPlaySampleBufferFallbackSongID: String?
    @ObservationIgnored var systemAudioStartupWatchdog: Task<Void, Never>?
    @ObservationIgnored var systemAudioPlaybackDidStart = false
    @ObservationIgnored var pendingSystemAudioSeek: (
        playID: UUID,
        songID: String,
        time: TimeInterval,
        shouldStart: Bool
    )?
    var isSystemAudioPlaybackActive = false
    /// 卡拉OK舞台开着。人声消除要拿到 PCM, 系统多声道播放器给不了。
    @ObservationIgnored private(set) var embeddedKaraokeFile: EmbeddedKaraokeFile?
    @ObservationIgnored private(set) var isKaraokeSessionActive = false
    /// 卡拉OK练习放慢(不变调)。只在舞台开着时由会话设置, 不写进播放设置。
    @ObservationIgnored var karaokePracticeRate: Float?
    private var systemAudioFallbackContext: (
        song: Song,
        url: URL,
        streamEpoch: UInt64
    )?
    /// 系统音乐库里这首自己导入的歌正由 Primuse 的 AVPlayer 直接播放文件, 不经 MusicKit。
    var appleMusicImportedFilePlaybackSongID: String?
    /// 这首导入的歌文件打不开过, 改回 MusicKit 播放。
    @ObservationIgnored var appleMusicImportedFileRejectedSongID: String?

    /// Stored backing for the queue. Each entry pairs a Song with a
    /// stable UUID — see `QueueEntry`. Mutate via `setQueue`,
    /// `clearQueue`, `moveQueueItems`, or `syncSongMetadata`; do NOT
    /// hand-edit from outside.
    @ObservationIgnored private var queueSnapshotRevision = 0
    var queueEntries: [QueueEntry] = [] {
        didSet { queueSnapshotRevision &+= 1 }
    }
    /// The rest of a request too large to install at once (see
    /// `QueueWindowPolicy`); topped up into `queueEntries` as playback nears
    /// the end of the window.
    @ObservationIgnored var queueContinuation: QueueContinuation? {
        didSet {
            queueContinuationReadTask?.cancel()
            queueContinuationReadTask = nil
        }
    }
    @ObservationIgnored var queueContinuationReadTask: Task<Void, Never>?
    @ObservationIgnored var queueContinuationWriteTask: Task<Void, Never>?
    /// Up Next entries the player added itself once a music queue ran out
    /// (#166); the queue list shows them under an "autoplay" divider.
    var autoContinuationEntryIDs: Set<UUID> = []
    @ObservationIgnored var autoContinuationTask: Task<Void, Never>?
    /// The last entry of a queue a top-up found nothing for, so the same dead
    /// end is not searched again on every prefetch.
    @ObservationIgnored var autoContinuationDeadEndEntryID: UUID?
    var currentIndex: Int = 0
    var shuffleEnabled = false {
        didSet {
            // 主动选择顺序或随机播放时退出每首停止；恢复会话和跨来源切换保留原有组合。
            if !isApplyingListeningPlayMode, !isRestoringPlaybackSession, !isMirroringFromAppleMusic,
               eachTrackStop != nil {
                eachTrackStop = nil
            }
            guard shuffleEnabled != oldValue else { return }
            if !isApplyingListeningPlayMode, !isRestoringPlaybackSession, !isMirroringFromAppleMusic {
                ListeningPlayModeStore.shared.update { $0.shuffleChanged() }
            }
            defer {
                if !isRestoringPlaybackSession { persistPlaybackSession(); syncRemoteTransportModesIfNeeded() }
            }
            // mirror task 同步 Apple Music shuffle 时跳过 — 不要再写回 AM
            // 触发 polling 抖动。本地播放时正常重建 shuffle order。
            if isMirroringFromAppleMusic { return }
            if isAppleMusicMode && !isPrimuseManagingAppleMusicQueue {
                AppServices.shared.appleMusic.setAppleMusicShuffle(shuffleEnabled)
                return
            }
            cancelPreparedQueueSuccessor()
            rebuildShuffleOrder()
            prefetchNextSong()
        }
    }
    var repeatMode: RepeatMode = .off {
        didSet {
            guard repeatMode != oldValue else { return }
            // 每首播完都停只在循环关着时成立;从锁屏、车机、Siri 或手表打开循环就换掉它。
            if repeatMode != .off, eachTrackStop != nil { eachTrackStop = nil }
            if !isApplyingListeningPlayMode, !isRestoringPlaybackSession, !isMirroringFromAppleMusic {
                ListeningPlayModeStore.shared.update { $0.repeatChanged() }
            }
            defer {
                if !isRestoringPlaybackSession { updatePlaybackState(); syncRemoteTransportModesIfNeeded() }
            }
            if isMirroringFromAppleMusic { return }
            if isAppleMusicMode && !isPrimuseManagingAppleMusicQueue {
                AppServices.shared.appleMusic.setAppleMusicRepeat(repeatMode)
                return
            }
            // Track-end, gapless and crossfade callbacks all re-read the
            // current repeat mode before committing their successor. Reusing
            // the active transport is therefore both safe and immediate.
            // `invalidateQueueTransitions()` is reserved for changes that
            // replace current transport ownership; it rebuilds the decoder
            // with a seek and creates an audible pause for policy-only edits.
            prefetchNextSong()
        }
    }

    /// 「单曲播一遍」「逐首播放」:循环关着时每首播完都停。和 `repeatMode` 合起来就是菜单里的
    /// `repeatBehavior`;对锁屏、车机、小组件、Apple Music 来说仍是循环关。
    var eachTrackStop: EachTrackStop? {
        didSet {
            guard eachTrackStop != oldValue else { return }
            if !isApplyingListeningPlayMode, !isRestoringPlaybackSession, !isMirroringFromAppleMusic {
                ListeningPlayModeStore.shared.update { $0.repeatChanged() }
            }
            guard !isRestoringPlaybackSession else { return }
            persistPlaybackSession()
            // Apple Music 同步过来的循环换掉它时不回写队列,免得同步来回打转。
            guard !isMirroringFromAppleMusic else { return }
            queueEndHoldDidChange(wasHolding: oldValue != nil && !isMedleyActive)
        }
    }

    /// 队列里「播完这首后停止」标在哪一条上。那一条自然播完就停,下一首就位;停过一次就摘掉。
    var queueStopAfterEntryID: UUID? {
        didSet {
            guard queueStopAfterEntryID != oldValue else { return }
            let currentEntryID = queueEntries.indices.contains(currentIndex) ? queueEntries[currentIndex].id : nil
            queueEndHoldDidChange(wasHolding: oldValue != nil && oldValue == currentEntryID)
        }
    }

    /// A-B 循环,只跟着当前这首(换歌就关掉,见 `currentSong`)。
    var abRepeat: ABRepeatState = .off {
        didSet {
            guard abRepeat != oldValue else { return }
            abRepeatJumpTask?.cancel()
            abRepeatJumpTask = nil
            if abRepeat.loop != nil || oldValue.loop != nil {
                queueEndHoldDidChange(wasHolding: oldValue.loop != nil)
            }
            switch abRepeat {
            case .off:
                plog("🔁 A-B off")
            case .pointA(let start):
                plog("🔁 A-B point A \(String(format: "%.2f", start))s")
            case .looping(let loop):
                plog("🔁 A-B loop \(String(format: "%.2f", loop.start))s–\(String(format: "%.2f", loop.end))s")
            }
        }
    }
    /// 离 B 不到一拍时排好的那一下准点跳回。
    @ObservationIgnored var abRepeatJumpTask: Task<Void, Never>?

    /// mirror task 写自己字段时设为 true, 让 didSet 跳过"再写回 Apple Music"
    /// 的副作用, 避免 mirror → setRepeat/setShuffle → polling → mirror 的回环。
    var isMirroringFromAppleMusic = false

    /// Set while a new queue takes its space's shuffle and repeat, so that
    /// switching them is not mistaken for the listener changing them.
    @ObservationIgnored var isApplyingListeningPlayMode = false

    /// MusicKit renders a contiguous segment; Primuse retains the complete
    /// queue and each occurrence's identity across providers and edits.
    var isPrimuseManagingAppleMusicQueue = false
    @ObservationIgnored var appleMusicQueueUpdateTask: Task<Void, Never>?

    // MARK: - DLNA Casting (推到外部 Renderer)

    /// 当前正在投屏的 RemoteRenderer。nil = 本机播放。
    /// 跟 isAppleMusicMode 一样作为路由开关: togglePlayPause / next / previous /
    /// seek 检测到 isCastingMode 后走 RemoteRendererController 而不是 audioEngine。
    var castingRenderer: RemoteRenderer?

    /// 跟当前 castingRenderer 对应的 SOAP controller。生命周期跟 castingRenderer 绑定。
    var castingController: RemoteRendererController?
    /// 投屏音量提交的防抖句柄，见 `pushVolumeToCastingRenderer`。
    @ObservationIgnored private var castingVolumePushTask: Task<Void, Never>?
    /// Orders asynchronous renderer commands. Any newer Play/Pause/ownership
    /// change makes an older network response observationally stale.
    var castingCommandGeneration: UInt64 = 0

    /// 1Hz 轮询 GetPositionInfo + GetTransportInfo 同步进度 / 播放状态。
    var castingPositionTask: Task<Void, Never>?

    /// 当前这首歌在渲染器上是否真的出过声。
    ///
    /// 投放模式没有解码器回调, 曲末只能靠轮询看到"设备停了"。刚装上 URI 还
    /// 没起播时设备也回 STOPPED, 所以必须先确认它播过, 那个停止才算曲末。
    var castingObservedRendererPlayback = false
    @ObservationIgnored var castingSession = DLNACastingSessionState()
    @ObservationIgnored var castingPreloadTask: Task<Void, Never>?
    @ObservationIgnored var castingActivityToken: NSObjectProtocol?

    /// Replacement Apple Music requests await the same renderer Stop instead
    /// of observing a temporarily detached controller and starting early.
    var appleMusicCastingHandoffTask: Task<Bool, Never>?
    var appleMusicCastingHandoffID = UUID()
    var appleMusicCastingHandoffController: RemoteRendererController?
    var appleMusicCastingHandoffRenderer: RemoteRenderer?
    var appleMusicPlaybackTask: Task<Void, Never>?
    var appleMusicTimeoutTask: Task<Void, Never>?
    var activeAppleMusicRequestID: UUID?
    /// 托管队列里 Apple Music 歌起不来时跳下一首的次数上限, 见
    /// `skipAfterAppleMusicStartFailure`。
    @ObservationIgnored var appleMusicStartFailureSkips = AppleMusicStartFailureSkipPolicy()
    var pendingAppleMusicRestoredPosition: (songID: String, time: TimeInterval)?
    private var appleMusicMirrorTask: Task<Void, Never>?
    /// Invalidates suspended observation tasks when playback changes owner.
    /// Cancellation alone is insufficient because a checked continuation can
    /// still resume once after `stopAppleMusic()` mutates the observed state.
    private var appleMusicMirrorGeneration: UInt64 = 0
    private var rescuedAppleMusicLyricsAliases: Set<String> = []
    /// 托管队列下 MusicKit 当前 entry 查不到对应队列行时记一次。镜像因此
    /// 两条分支都不收养, currentSong 会停在上一首 —— 每次跃迁只打一行。
    @ObservationIgnored private var didLogUnmappedAppleMusicEntry = false
    /// 镜像里正在记的这次 Apple Music 播放, 见 `recordAppleMusicListening`。
    @ObservationIgnored private var appleMusicListening: AppleMusicListeningPolicy.Progress?
    private var musicVideoTimeObserver: Any?
    private var musicVideoEndObserver: NSObjectProtocol?
    private var musicVideoStatusObservation: NSKeyValueObservation?
    private var musicVideoTimeControlObservation: NSKeyValueObservation?
    private var musicVideoFailedObserver: NSObjectProtocol?
    var musicVideoObserverGeneration: UInt64 = 0
    var pendingMusicVideoPlayID: UUID?
    var musicVideoSeekActivityEvidence: MusicVideoSeekActivityEvidence?
    let radioPlaybackController = RadioPlaybackController()
    var radioLiveStreamSource: RadioLiveStreamSource?
    var radioUsesDecodedTransport = false
    var radioPrefersDecodedTransport = false
    var radioDidAttemptDecodedFallback = false
    var radioDecodedFallbackNeedsValidation = false
    /// Ephemeral direct URL for the active station. Source-backed streams can
    /// contain access tokens, so this value never enters `RadioStation`,
    /// persistence, widgets, or CloudKit payloads.
    var radioResolvedStreamURL: URL?
    var pendingRadioResolutionID: UUID?
    var radioStationOrder: [RadioStation] = []
    var radioReconnectTask: Task<Void, Never>?
    var radioReconnectAttempt = 0
    var radioPlaybackStartedAt: Date?
    /// AVAssetResourceLoader 对 delegate 是弱引用, 流式播放期间必须强持有。
    private var musicVideoStreamingLoader: MusicVideoStreamingLoader?
    #if os(iOS)
    private var isCarPlaySceneActive = false
    private var isCarAudioRouteConnected = false
    private var carPlayConnectObserver: NSObjectProtocol?
    private var carPlayDisconnectObserver: NSObjectProtocol?
    private var carAudioRouteObserver: NSObjectProtocol?
    #endif

    // MARK: - Shuffle Order
    var shuffledIndices: [Int] = []
    var shufflePosition: Int = 0
    /// Pre-computed next round used by repeat-all wrap-around. Generated on
    /// first demand from queue preview or prefetch so `nextSongInQueue` and
    /// `advanceToNextIndex` adopt exactly the visible order. Cleared on any
    /// structural change to `queue` / shuffle state.
    @ObservationIgnored var pendingNextShuffleIndices: [Int]?
    /// Invalidates prepared gapless transitions when queue order changes.
    var queueGeneration = 0
    /// Bumped by every queue install and every `play(queueIDs:)`. A request
    /// still being prepared off the main actor drops itself once a newer one
    /// has started or another queue has landed in the meantime.
    @ObservationIgnored var queueRequestToken: UInt64 = 0
    /// The successor the last prefetch planned for. A reachability verdict
    /// only matters to the transport when it changes this slot.
    @ObservationIgnored var plannedSuccessorEntryID: UUID? { didSet { transitionSuccessorMayHaveChanged() } }
    @ObservationIgnored let transitionBoundary = TransitionBoundaryState()
    var activeDecoderKind: DecoderKind = .native
    var activeDSDPlaybackMode: DSDPlaybackMode = .pcm
    /// 当前这首歌的取流计划。一次播放内固定不变, 换歌时由 `playFromURL`
    /// 从新解析出来的 URL 重新确定 —— 播放途中 Wi-Fi 与蜂窝互切只对下一首
    /// 生效, 不会让正在播的这首换一条取流路径。
    var activeTranscodePlan: SourceTranscodePlan = .original
    @ObservationIgnored var adaptiveTranscodeFallbackPlayID: UUID?

    // MARK: - Sleep Timer
    var sleepTimerEndDate: Date?
    /// 这一次定时从什么时候开始算(延长不改它),倒计时环按它画剩下的比例。
    var sleepTimerStartDate: Date?
    var sleepTimerTask: Task<Void, Never>?
    /// "曲终停止" 模式: 持有当前歌曲的 id, 一旦切到下一首 (或 currentSong
    /// 变 nil) 立即 pause。比固定分钟数更智能 ── 不会在曲子中间硬切。
    var sleepStopAfterSongID: String? {
        didSet {
            if let oldValue, sleepStopAfterSongID == nil,
               selectedChapterSleep?.chapter.songID == oldValue { selectedChapterSleep = nil }
            if sleepStopAfterSongID != oldValue { synchronizeAppleMusicQueue() }
        }
    }
    var selectedChapterSleep: SpokenWordSleepSelection?
    /// "本章结束后停止": 锁在当前条目的当前章节上, 播放头越过它就暂停。
    var sleepStopAfterChapter: SpokenWordChapterSleepLock?
    /// "本书结束后停止": 锁住这本书在队列里的条目, 播到最后一条时转成曲终停止。
    var sleepStopAfterBook: SpokenWordBookSleepLock?

    // MARK: - Spoken word

    /// Chapter marks for the current item, empty for everything without them.
    /// Populated off the main actor after playback starts; see
    /// `AudioPlayerService+SpokenWord`.
    var originalSpokenWordChapters: [MediaChapter] = []
    /// Which of `spokenWordChapters` covers the play head, or nil before the
    /// first mark. Refreshed on the playback clock.
    var currentChapterIndex: Int?
    /// True while the current item is spoken word, including podcasts.
    var currentItemIsSpokenWord = false
    /// 有声书「单章循环」锁定的章节。与音乐的 `repeatMode` / `ListeningPlayModeLedger` 隔离，
    /// 不污染音乐的循环设置；切到另一本书或离开有声书时自动关闭。
    var spokenWordChapterRepeat: SpokenWordChapterRepeatTarget? {
        didSet {
            guard spokenWordChapterRepeat != oldValue else { return }
            spokenWordChapterRepeatJumpTask?.cancel()
            spokenWordChapterRepeatJumpTask = nil
            queueEndHoldDidChange(wasHolding: oldValue != nil)
            if let target = spokenWordChapterRepeat {
                plog("🔁 Audiobook chapter repeat on: song=\(target.songID) chapter=\(target.chapterIndex.map(String.init) ?? "file")")
            } else {
                plog("🔁 Audiobook chapter repeat off")
            }
        }
    }
    @ObservationIgnored var spokenWordChapterRepeatJumpTask: Task<Void, Never>?
    /// 从目录或书详情页点「单章循环播放」切到别的章时，先挂在这里等新章落位后接管。
    @ObservationIgnored var pendingSpokenWordChapterRepeat: SpokenWordChapterRepeatTarget?
    @ObservationIgnored var isSeekingForSpokenWordChapterRepeat = false
    @ObservationIgnored var isSkippingSpokenWordBackward = false
    /// 智能速度(REQ-174):「已节省」的记账,和上次为它重发锁屏进度时这一段拿掉了多少。
    @ObservationIgnored var smartSpeedSavingsMeter = SmartSpeedSavingsMeter()
    @ObservationIgnored var smartSpeedNowPlayingBaseline: TimeInterval = 0
    /// 正在放的是环境音:播放页换成环境音的版式,全屏很快进休憩层。换条目、改分类时跟着更新,
    /// 播放页每次重画只读这一个值,不逐次去分类。
    var currentItemIsAmbient = false
    @ObservationIgnored var lastSpokenWordPositionSave: TimeInterval = 0
    @ObservationIgnored var chapterLoadTask: Task<Void, Never>?
    @ObservationIgnored var chapterLoadedSongID: String?
    /// 服务端自己记进度的源(Audiobookshelf、Ting Reader):换条目时去服务端取位置与章节的那一次。
    @ObservationIgnored var serverSpokenWordStateTask: Task<Void, Never>?
    @ObservationIgnored var serverSpokenWordStateRequestID: UUID?
    /// 那次读取还没回来的那一条。这期间不往服务端报位置:本机开播用的可能是旧位置,
    /// 报上去会盖掉别的客户端刚记的更新的位置。
    @ObservationIgnored var serverSpokenWordStateSongID: String?
    /// 服务端的位置在开播之后才到、而且比本机新:记着开播时的起点,下一拍还停在起点附近
    /// (用户没自己拖过、也没听多久)就改从服务端的位置续。
    @ObservationIgnored var pendingServerSpokenWordResume: (songID: String, anchor: TimeInterval)?
    /// 上一次报给服务端的位置;本机 15 秒存一次,服务端 30 秒报一次。
    @ObservationIgnored var lastServerSpokenWordPositionPush: TimeInterval = 0
    /// Set while a resume seek is in flight so the position writer cannot
    /// store the zero the clock reports before the seek lands.
    @ObservationIgnored var pendingSpokenWordResumeSongID: String?
    /// Where the next item should start instead of its remembered position:
    /// a bookmark in another item of the book, tapped in the contents.
    @ObservationIgnored var pendingSpokenWordSeekOverride: (songID: String, position: TimeInterval)?
    /// 有声内容停下的那一刻(暂停、来电打断、出错停住都算)。继续时按停了多久往回退(智能回退,#363)。
    @ObservationIgnored var spokenWordStoppedAt: (songID: String, at: Date)?
    /// 停着的时候自己挪过位置(拖进度、跳章节、点书签或字幕):就从挑的地方开始,不再回退。
    @ObservationIgnored var spokenWordRepositionedWhilePaused = false
    /// 本机最后一次动当前这一条的时间:换到它、在它上面存位置。这本书在别的设备上听到的另一条
    /// 要比它晚,才算听到了更新的地方(`spokenWordFollowTarget`)。
    @ObservationIgnored var spokenWordLocalTouchAt: Date?
    /// 当前这一条所在那本书在服务端设的片头 / 片尾秒数(Ting Reader)。
    @ObservationIgnored var currentSpokenWordIntroOutro: SpokenWordIntroOutro?
    /// The playing item's book, grouped from its own items, kept between
    /// saved positions. See `currentSpokenWordBook`.
    @ObservationIgnored var spokenWordBookCache = SpokenWordCurrentBookCache()
    /// 歌曲模型不在内存里时从曲库目录问来的归书(哪一首属于哪本书、哪档节目)。见 `catalogBookPlacement(of:)`。
    @ObservationIgnored var spokenWordCatalogBooks = SpokenWordCatalogBooks()
    /// The current book's items in queue order, with the key they were
    /// collected for. See `currentBookItemIDs`.
    @ObservationIgnored var currentBookItemIDsCache: (key: String, ids: [String])?
    /// The whole-book summary at the stored position, with the key it was
    /// added up for. See `spokenWordNowPlayingSummary(live:)`.
    @ObservationIgnored var spokenWordSummaryCache: (key: String, summary: SpokenWordNowPlayingSummary)?
    /// The playing part's place in the book, with its key. See
    /// `spokenWordPartPosition`.
    @ObservationIgnored var spokenWordPartPositionCache: (key: String, part: SpokenWordPartPosition?)?

    // MARK: - Medley

    /// True while the queue is a medley (`AudioPlayerService+Medley`).
    var isMedleyActive = false
    // crash-pattern: allow song-id-collection-property active medley queue IDs bounded by QueueWindowPolicy.windowLimit
    @ObservationIgnored var medleySongIDs: Set<String> = []
    // crash-pattern: allow song-id-collection-property active medley songs with user-set playback ranges bounded by queue window
    @ObservationIgnored var medleyChosenRangeSongIDs: Set<String> = []
    // crash-pattern: allow song-id-collection-property active medley songs checked for cached lyrics in this medley session
    @ObservationIgnored var medleyLyricsCheckedSongIDs: Set<String> = []
    // crash-pattern: allow song-id-collection-property active medley songs analysed for audio highlights in this medley session
    @ObservationIgnored var medleyAudioCheckedSongIDs: Set<String> = []
    /// Finds the highlights of the next slices while the current one plays.
    @ObservationIgnored var medleyHighlightTask: Task<Void, Never>?
    /// Re-applies the current song's playback range shortly after it was edited.
    @ObservationIgnored var playbackRangeRefreshTask: Task<Void, Never>?
    @ObservationIgnored var isInstallingMedleyQueue = false

    var displayLink: Timer?
    @ObservationIgnored var playbackClockTickGate = PlaybackClockTickGate()
    /// Completion callbacks from AVAudioPlayerNode are occasionally lost after
    /// route changes. Keep a near-end progress watchdog so a drained first
    /// track cannot leave a non-empty queue stuck forever.
    var lastEngineProgressSample: TimeInterval?
    var nearEndStallSampleCount = 0
    let nativeDecoder = NativeAudioDecoder()
    let ffmpegDecoder = FFmpegAudioDecoder()
    let radioFLACDecoder = RadioFLACAudioDecoder()

    /// 一次性 hint: 搜索页点歌词命中结果时填入, NowPlayingView 加载好歌词后
    /// 用这串文本 fuzzy match 找到对应 LyricLine.timestamp 并 seek。命中后
    /// NowPlayingView 调 `clearPendingLyricsJump()` 清空。
    /// userInfo: (songID, snippet)。songID 防止匹配到错首歌 (用户快速切歌)。
    private(set) var pendingLyricsJump: (songID: String, snippet: String)?
    let assetReaderDecoder = AssetReaderDecoder()
    private let streamingDecoder = StreamingDownloadDecoder()
    @ObservationIgnored var activeStreamingDownloadPreparation:
        ActiveStreamingDownloadPreparation?
    @ObservationIgnored private var streamingDownloadRetirement:
        StreamingDownloadRetirement?
    var decodingTask: Task<Void, Never>?
    var prefetchTask: Task<Void, Never>?
    /// The song after the current one, opened ahead of time
    /// (AudioPlayerService+PreparedStart).
    @ObservationIgnored var preparedStart: PreparedPlaybackStart?
    @ObservationIgnored var preparedStartTask: Task<Void, Never>?
    @ObservationIgnored var preparingStartEntryID: UUID?
    @ObservationIgnored var preparingStartSongID: String?
    var gaplessPreparationTask: Task<Void, Never>?
    var gaplessFollowupTask: Task<Void, Never>?
    /// The boundary transition whose successor `gaplessPreparationTask` is
    /// decoding. A cancellation marks it stale once its buffers already sit
    /// behind the current track's final buffer.
    @ObservationIgnored var gaplessPreparationTransition: GaplessTransitionState?
    /// The preparation loop that a gapless boundary promoted to the current
    /// track's decoder, so a traversal edit can re-arm its follow-up.
    @ObservationIgnored var activeGaplessFeed: ActiveGaplessFeed?
    /// Waits for the outgoing song to reach its closing silence and starts a
    /// prepared sample-rate handoff there.
    @ObservationIgnored var sampleRateHandoffWatchTask: Task<Void, Never>?
    var crossfadeStartupTask: Task<Void, Never>?
    var crossfadeDecodingTask: Task<Void, Never>?
    var crossfadeAttemptID: UUID?
    @ObservationIgnored var pendingManualSkipCrossfade: PendingManualSkipCrossfade?
    /// Marks left by the two funnels every `startCrossfade` exit passes
    /// through; `ManualSkipCrossfadePolicy.outcome` reads them back.
    @ObservationIgnored var lastCommittedCrossfadeAttemptID: UUID?
    @ObservationIgnored var lastFailedCrossfadeAttemptID: UUID?
    /// The automatic transition that last failed to prepare, so the progress
    /// tick retries the same successor only every couple of seconds (it may be
    /// finishing its download) instead of on every tick.
    @ObservationIgnored var lastFailedAutomaticCrossfade: (playID: UUID, entryID: UUID, uptime: TimeInterval)?
    var committedCrossfade: CommittedCrossfade? {
        didSet { syncPumpLease() }
    }
    var crossfadeTimer: Timer?
    var crossfadeTimerAttemptID: UUID?
    var crossfadeTriggered = false
    @ObservationIgnored var silenceProfiles: [String: AudioSilenceProfile] = [:]
    @ObservationIgnored let transitionLeadingTrims = TransitionLeadingTrimLedger()
    @ObservationIgnored var smartMixAnalyses: [String: SmartMixTrackAnalysis] = [:]
    @ObservationIgnored private var smartMixPlatformAnalysisTasks: [
        String: SmartMixPlatformAnalysisTask
    ] = [:]
    /// Crossfade 提交后 currentSong 已经切到淡入曲, 但 primary node 在 ramp
    /// 完成前仍属于淡出曲。进度更新据此改读 crossfade node 的独立时钟,
    /// swap 后再无缝回到 primary node。
    var isCrossfading = false {
        didSet { syncPumpLease() }
    }
    var playID: UUID? {
        didSet {
            if playID != oldValue {
                adaptiveTranscodeFallbackPlayID = nil
                replayGainAnalysisTask?.cancel()
                replayGainAnalysisTask = nil
                replayGainAnalysisIdentity = nil
            }
            syncPumpLease()
        }
    }
    @ObservationIgnored var replayGainAnalysisTask: Task<Void, Never>?
    @ObservationIgnored var replayGainAnalysisIdentity: String?
    var replayGainSnapshots: [String: ReplayGainPlaybackSnapshot] = [:]
    @ObservationIgnored var replayGainSnapshotGeneration = UUID()
    /// 起播计时的起点（`play(song:)` 入口）。`⏱️ play` 行按它报到各阶段的累计
    /// 耗时，用来分清「点了歌好一会儿才出声」的时间花在哪一段（#170）。
    @ObservationIgnored private var playStartTimeline: (playID: UUID, startedAt: TimeInterval)?
    /// 解码泵不再跑在 MainActor 上, 所以它们无法直接读 playID / crossfade 状态。
    /// 这三个值每次变化都推到 lease 里, 泵按缓冲逐块同步查询归属, 既不用回主
    /// actor, 判定规则也仍然只有 `CrossfadePumpContinuationPolicy` 一处。
    ///
    /// 交叉淡入在 commit 时就把 playID 轮换给下一首, 但换出的那一首还要继续
    /// 播放完整段 ramp。喂 primary 节点的解码泵因此在转场结束(或被取消)之前
    /// 保留调度资格, 否则 overlap 超过 `decodedAudioLookahead` 时淡出轨会在
    /// ramp 中途断流, 直接变成静音。
    @ObservationIgnored let pumpLease = PlaybackOwnershipLease<UUID>()
    @ObservationIgnored var activeDecodedBufferGate: DecodedBufferGate?
    var activeDecodedBufferGatePlayID: UUID?
    var decodedBufferUnhealthySampleCount = 0
    var decodedBufferHealthySampleCount = 0
    var decodedBufferRecoveryAttempts = 0
    var decodedBufferRecoveryInProgress = false
    var lastDecodedBufferSampleUptime: TimeInterval?
    var decodedBufferDiagnosticUnderflowStartedAt: TimeInterval?
    var decodedBufferDiagnosticEpisodeCount = 0
    var lastDecodedBufferRecoveryAt: Date?
    var remotePlaybackBufferingStartedAt: TimeInterval?

    private var errorDismissTask: Task<Void, Never>?
    @ObservationIgnored var interruptionResumePolicy = PlaybackInterruptionResumePolicy()
    @ObservationIgnored var playbackAdvancePolicy = PlaybackAdvanceEligibilityPolicy()
    @ObservationIgnored var localPipelineAdvanceTicket: PlaybackAdvanceTicket?
    var configurationRecoveryOwnerPlayID: UUID?
    private var outputPipelineConfiguration: (token: UUID, playID: UUID)?
    /// The AirPlay-return rebuild deliberately toggles AVAudioSession inactive
    /// and active while retaining one play generation. Both transitions may
    /// emit engine configuration notifications; absorb them only while that
    /// generation still targets the built-in route.
    var localRouteFocusRecoveryOwnerPlayID: UUID?
    var configurationRecoveryActivityEvidence: ConfigurationRecoveryActivityEvidence?
    private var configurationRecoveryTask: Task<Void, Never>?
    /// A hardware-configuration candidate that may recover only after a short
    /// settle window. An actual interruption cancels it and owns all resume
    /// authorization through PlaybackInterruptionResumePolicy instead.
    private var configurationRecoveryPendingSongID: String?
    private var appActivationInterruptionRecoveryTask: Task<Void, Never>?
    private var bluetoothHFPResumeWatchdogTask: Task<Void, Never>?
    private var authorizedResumeVerificationTask: Task<Void, Never>?
    var lastPublishedPlaybackWasActive = false
    @ObservationIgnored var nowPlayingTransportRepublishGeneration: UInt64 = 0
    var needsPlaybackRecovery = false
    var pendingRecoveryTime: TimeInterval = 0
    /// A restored queue has no live decoder to preserve. Its first remote Play
    /// may try a Range seek, but must never wait for complete-file
    /// materialization merely to reconstruct a cold process.
    var pendingRecoveryIsColdSessionRestore = false
    /// 其他 app 的录音会话把蓝牙切到 HFP 时挂起的曲目。此刻
    /// startPlaying 会 setActive 抢回会话、打断对方录音, 只能等路由
    /// 离开 HFP 后由 attemptBluetoothHFPDeferredResume 消费。绑定曲目 ID
    /// 可防止挂起期间切歌后恢复到错误的播放 generation。
    private var bluetoothHFPSuspendedSongID: String?

    /// 最近一段时间 gapless boundary 触发的时间戳, 用于侦测 partial-cache
    /// 引起的死循环 (boundary 反复在几秒内连续触发, 队列里 1-2 首坏歌
    /// 互相切来切去)。窗口外的记录会被丢掉。
    var recentBoundaryTimes: [Date] = []

    /// A queue whose source is unavailable can otherwise recurse through every
    /// item in a few milliseconds. Keep ordinary corrupt-file skipping useful,
    /// but bound one continuous failure chain so UI/log/CPU remain responsive.
    var isFailureAdvanceChainActive = false
    var consecutiveFailureAdvanceCount = 0
    /// 缓存副本解不出来、已经删掉从源头重取过的歌(#48), 每首每次启动只重取一次。
    @ObservationIgnored private var undecodableCacheRefetches = UndecodableCachedAudioRefetchLedger()

    let playbackSettings: PlaybackSettingsStore
    @ObservationIgnored let mediaRemote: any MediaRemoteControlling
    @ObservationIgnored private let activateAudioSession: @MainActor (Bool) throws -> Void
    @ObservationIgnored nonisolated(unsafe) var libraryRemovalObservers: [NSObjectProtocol] = []
    @ObservationIgnored var pendingLibraryRemovalIDs: Set<String> = []
    @ObservationIgnored var pendingPrunedSourceIDs: Set<String> = []
    @ObservationIgnored var isReconcilingLibraryRemovals = false
    @ObservationIgnored var libraryReconciliationTask: Task<Void, Never>?

    deinit {
        for observer in libraryRemovalObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    init(
        sourceManager: SourceManager? = nil,
        library: MusicLibrary? = nil,
        playbackSettings: PlaybackSettingsStore = PlaybackSettingsStore(),
        playbackSessionStore: PlaybackSessionStore = PlaybackSessionStore(),
        musicSessionMemoryStore: MusicSessionMemoryStore = .shared,
        queueBookmarkStore: QueueBookmarkStore = .shared,
        mediaRemote: any MediaRemoteControlling = SystemMediaRemoteClient(),
        audioEngine: AudioEngine = AudioEngine(),
        activateAudioSession: @escaping @MainActor (Bool) throws -> Void = {
            try AudioSessionManager.shared.requirePlaybackSession(reacquiringLocalRouteFocus: $0)
        }
    ) {
        self.sourceManager = sourceManager
        self.library = library
        artistNameConfiguration = library?.artistNameConfiguration
            ?? ArtistNameConfiguration.load(from: .standard)
        self.playbackSettings = playbackSettings
        self.mediaRemote = mediaRemote
        self.playbackSessionStore = playbackSessionStore
        self.musicSessionMemoryStore = musicSessionMemoryStore
        musicSessionMemoryStore.bindStartupLibrary(library)
        self.queueBookmarkStore = queueBookmarkStore
        self.playbackSessionPersistence = PlaybackSessionPersistenceCoordinator(
            store: playbackSessionStore
        )
        self.activateAudioSession = activateAudioSession
        self.audioEngine = audioEngine
        equalizerService = EqualizerService(audioEngine: audioEngine, outputMode: playbackSettings.outputMode)
        audioEffectsService = AudioEffectsService(audioEngine: audioEngine, settingsStore: playbackSettings)
        musicHapticsEngine = MusicHapticsEngine()
        applySpatialAudioSettings()
        syncEffectsGraphExtras()
        applyPlaybackRate()
        configureMusicHaptics()
        observeSpatialAudioSettings()
        observePlaybackRate()
        configureAirPlayBufferedPlaybackObservers()
        observeShufflePreference()
        #if os(macOS)
        audioEngine.exclusiveOutputRequested = playbackSettings.exclusiveOutputEnabled
        #endif
        observeOutputPipelineSettings()
        observeReplayGainSettings()
        observeSpokenWordClassification()
        observeSpokenWordListeningAids()
        observeNowPlayingArtworkCache()
        observeLibrarySongRemovals()
        NotificationCenter.default.addObserver(
            forName: .primuseArtistNameConfigurationDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let configuration = notification.object as? ArtistNameConfiguration else { return }
            Task { @MainActor [weak self, configuration] in
                guard let self else { return }
                self.artistNameConfiguration = configuration.normalized()
                self.updateNowPlayingInfo()
                self.updatePlaybackState()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .primuseSourceSecurityScopeWillChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let sourceID = notification.userInfo?["sourceID"] as? String else {
                return
            }
            MainActor.assumeIsolated {
                guard let self, self.currentSong?.sourceID == sourceID else { return }
                self.suspendPlaybackPreservingSelection(
                    reason: "source-security-scope-change"
                )
            }
        }
        #if os(iOS)
        observeCarAudioRouteState()
        observeAudioSessionMixingSetting()
        applyApplicationVolumeSetting()
        observeApplicationVolumeSetting()
        observeLockScreenLyricsSetting()
        observeLockScreenLyricsChanges()
        observeWidgetLyricsDemand()
        #endif
        observeLikedSongChanges()

        // 服务端曲库源(Subsonic/Navidrome、Jellyfin/Emby/Plex 等)回报回调 —— 把
        // ScrobbleService 的播放事件按源路由到对应 connector。非服务端源 no-op。
        // 播放时间在这里定下: 没送到要补报时, 服务器照它记。
        // 音乐看开关(「向服务器回传音乐播放记录」);有声内容一律回传,Jellyfin / Emby / Plex 上
        // 等这个文件放完再报(`reportSpokenWordFinishedToServer`),免得听几分钟就把整本标成听过、清掉续播位置。
        ScrobbleService.shared.serverScrobbleHandler = { [weak self] song, submission in
            guard let manager = self?.sourceManager else { return }
            let isSpokenWord = SpokenWordStore.shared.kind(for: song).isSpokenWordListening
            let playedAt = Date()
            Task {
                await manager.reportServerScrobble(
                    for: song,
                    moment: submission ? .listenedEnough : .started,
                    isSpokenWord: isSpokenWord,
                    playedAt: playedAt
                )
            }
        }

        // Defer heavy system registrations to avoid blocking first frame
        Task { @MainActor [weak self] in
            #if os(iOS)
            // 类别第一次配好之前先把混音偏好交过去, 一开始就是用户选的那种。
            self?.applyAudioSessionMixing()
            #endif
            AudioSessionManager.shared.prepareForPlayback()
            self?.setupRemoteCommands()
            self?.setupAudioSessionCallbacks()
        }

        // Apple Music 路径 (SearchView 直接点 catalog row) 不走我们的 play(song:),
        // 用 notification 解耦让 player 主动让出 audio session + 清 currentSong,
        // 这样 mini player 才能切到 AppleMusicAccessory。
        NotificationCenter.default.addObserver(
            forName: .primuseAppleMusicWillPlay,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let requestID = notification.object as? UUID
            Task { @MainActor [weak self, requestID] in
                guard let requestID else { return }
                self?.yieldToAppleMusic(requestID: requestID)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .primuseRadioStationsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRadioStationOrder()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releasePausedPipelineIfIdle()
            }
        }
        observePlaybackRangeChanges()
    }

    private var seekTimeOffset: TimeInterval = 0
    @ObservationIgnored var seekTask: Task<Void, Never>?
    @ObservationIgnored var pausedLocalPipeline: PausedLocalPipeline?
    @ObservationIgnored var pausedPipelineExpirationTask: Task<Void, Never>?
    /// Advanced by every interruption and hardware change: either may have
    /// stopped or replaced what a paused pipeline holds.
    @ObservationIgnored var transportDisturbanceGeneration: UInt64 = 0
    /// The play generation whose last buffer has already gone to the node.
    @ObservationIgnored var finalBufferScheduledPlayID: UUID?
    /// The local seek or rebuild in flight and whether it starts playback.
    @ObservationIgnored var pendingLocalSeek: (playID: UUID, startsPlayback: Bool, isRecovery: Bool)?
    /// A rebuild still waiting for its first decoded buffer. A hardware change
    /// in that window rebuilds only the output before the first buffer plays,
    /// instead of cancelling the fetch and starting the whole rebuild over.
    @ObservationIgnored var seekAwaitingFirstBufferPlayID: UUID?
    @ObservationIgnored var seekOutputRebuildPendingPlayID: UUID?

    // MARK: - Now Playing Info

    #if os(iOS)
    @ObservationIgnored private var systemLyricsLoadTask: Task<Void, Never>?
    @ObservationIgnored private var systemLyricsRetryTask: Task<Void, Never>?
    @ObservationIgnored private var systemLyricsLoadGeneration: UInt64 = 0
    @ObservationIgnored private var systemLyricsEmptyResultCount = 0
    @ObservationIgnored private var systemLyricsSongID: String?
    @ObservationIgnored private var systemLyrics: [LyricLine] = []
    /// `systemLyrics` 里能驱动锁屏行的子集。锁屏每 0.5s 刷一次,
    /// 过滤只跟歌词文档有关, 所以随 `systemLyrics` 一起缓存。
    @ObservationIgnored private var systemSynchronizedLyrics: [LyricLine] = []
    @ObservationIgnored var lastPublishedLockScreenLyricsPresentation:
        NowPlayingLyricsMetadataPresentation?
    /// 最近一次把歌词行发布给 MediaRemote 的时刻, 用于 1 秒限流。
    @ObservationIgnored var lastLockScreenLyricsPublishAt: Date?
    /// 限流窗口内到达的那一行: 不丢弃, 窗口结束后补发(通常 0.5 秒的时钟
    /// tick 会先到并发出去)。
    @ObservationIgnored var pendingLockScreenLyricsPublish = false
    @ObservationIgnored private var lockScreenLyricsCatchUpTask: Task<Void, Never>?
    /// 标识当前补发任务的归属。任务句柄本身无法在闭包里和自己比较, 用这个
    /// 单调递增的令牌代替身份比较: 只有仍然是最新一次调度的任务才可以清空
    /// 句柄, 否则被取消的旧任务会抹掉后继任务的句柄。
    @ObservationIgnored private var lockScreenLyricsCatchUpToken: UInt64 = 0
    /// CarPlay 主标题下一行的准点发布任务, 令牌用法同上面的补发任务。
    @ObservationIgnored private var carTitleLyricsBoundaryTask: Task<Void, Never>?
    @ObservationIgnored private var carTitleLyricsBoundaryToken: UInt64 = 0
    @ObservationIgnored private var carTitleLyricsBoundaryFireDate: Date?
    /// 输出缓冲加线路延迟。读取要走 IPC, 路由变化时刷新, 歌词 tick 只读这份快照。
    @ObservationIgnored private var audioSessionOutputDelay: TimeInterval = 0
    @ObservationIgnored private var lastPublishedWidgetLyricsSignature: String?
    @ObservationIgnored private var lyricsWidgetConfigurationRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastLyricsWidgetConfigurationRefreshAt = Date.distantPast
    @ObservationIgnored private var hasInstalledLyricsWidgetSurface = false
    @ObservationIgnored private var lastWidgetLyricsDemandAt = Date.distantPast
    @ObservationIgnored private var hasInstalledSmallLyricsWidget = false
    @ObservationIgnored private var publishedWidgetLyricsRange: Range<Int>?
    @ObservationIgnored private var lastSmallWidgetLyricIndex: Int?

    private var widgetLyricsSharingEnabled: Bool {
        WidgetSettings.syncEnabled()
            && WidgetSettings.widgetEnabled(PrimuseConstants.widgetLyricsEnabledKey)
            && WidgetSettings.sharedDataScope().includesLyrics
    }

    private var shouldPublishWidgetLyrics: Bool {
        widgetLyricsSharingEnabled && hasInstalledLyricsWidgetSurface
    }

    private var shouldLoadLyricsForSystemSurfaces: Bool {
        #if DEBUG
        if LyricsLiveActivityService.isProbeEnabled { return true }
        #endif
        return systemNowPlayingLyricsEnabled || shouldPublishWidgetLyrics
    }

    private var systemNowPlayingLyricsEnabled: Bool {
        shouldForceAudioOnly
            ? CarPlaySettingsStore.shared.configuration.lyricsPosition.isEnabled(phoneEnabled: playbackSettings.lockScreenLyricsEnabled)
            : playbackSettings.lockScreenLyricsEnabled
    }

    private func refreshSystemLyricsPresentation() {
        if !shouldLoadLyricsForSystemSurfaces { resetSystemLyricsState() }
        updateNowPlayingInfo()
        if systemLyricsSongID != currentSong?.id {
            loadLyricsForSystemSurfacesIfNeeded(for: currentSong)
        }
    }

    private func observeLockScreenLyricsSetting() {
        withObservationTracking {
            _ = playbackSettings.lockScreenLyricsEnabled
            _ = CarPlaySettingsStore.shared.configuration.lyricsPosition
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSystemLyricsPresentation()
                self.observeLockScreenLyricsSetting()
            }
        }
    }

    private func prepareLyricsForSystemSurfaces(previousSong: Song?) {
        let previousIdentity = previousSong.map { ($0.id, $0.lyricsFileName) }
        let currentIdentity = currentSong.map { ($0.id, $0.lyricsFileName) }
        guard previousIdentity?.0 != currentIdentity?.0
                || previousIdentity?.1 != currentIdentity?.1 else { return }

        resetSystemLyricsState()
        refreshInstalledLyricsWidgetDemand()
        loadLyricsForSystemSurfacesIfNeeded(for: currentSong)
    }

    /// Lyrics loading can reach a remote sidecar or metadata provider. Only do
    /// that work for a widget when the user has actually placed a lyrics-capable
    /// family on the Home Screen; lock-screen lyrics remains independently gated.
    func refreshInstalledLyricsWidgetDemand(force: Bool = false) {
        guard widgetLyricsSharingEnabled else {
            hasInstalledSmallLyricsWidget = false
            clearWidgetLyricsSnapshotIfNeeded()
            if !shouldLoadLyricsForSystemSurfaces {
                resetSystemLyricsState()
            }
            return
        }
        guard lyricsWidgetConfigurationRefreshTask == nil else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastLyricsWidgetConfigurationRefreshAt) >= 15 else {
            return
        }

        lyricsWidgetConfigurationRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.lyricsWidgetConfigurationRefreshTask = nil
                self.lastLyricsWidgetConfigurationRefreshAt = Date()
            }

            guard let configurations = try? await WidgetCenter.shared.currentConfigurations()
            else { return }
            if #available(iOS 26.0, *) {
                self.hasInstalledSmallLyricsWidget = configurations.contains {
                    $0.kind == "LyricsWidget" && $0.family == .systemSmall
                }
            }
            // 经典款的中号写正唱到的那一句, 大号有歌词面板。
            let isInstalled = configurations.contains { configuration in
                configuration.kind == "LyricsWidget"
                    || (configuration.kind == "NowPlayingWidget"
                        && configuration.family == .systemLarge)
                    || (configuration.kind == "NowPlayingClassicWidget"
                        && (configuration.family == .systemMedium || configuration.family == .systemLarge))
            }
            guard isInstalled != self.hasInstalledLyricsWidgetSurface else {
                if isInstalled { self.publishOrLoadWidgetLyrics() }
                return
            }

            self.hasInstalledLyricsWidgetSurface = isInstalled
            if isInstalled {
                self.publishOrLoadWidgetLyrics()
            } else {
                self.clearWidgetLyricsSnapshotIfNeeded()
                if !self.shouldLoadLyricsForSystemSurfaces {
                    self.resetSystemLyricsState()
                }
            }
        }
    }

    /// 锁屏歌词开着时这首的歌词往往已经读好:直接交给小组件,不再读一遍;还没读才去读。
    private func publishOrLoadWidgetLyrics() {
        if systemLyricsSongID == currentSong?.id, !systemLyrics.isEmpty {
            publishWidgetLyricsIfNeeded()
        } else if systemLyricsLoadTask == nil, systemLyricsSongID != currentSong?.id {
            loadLyricsForSystemSurfacesIfNeeded(for: currentSong)
        }
    }

    /// 小组件拿不到这首的歌词时会叫一声(`WidgetLyricsDemandSignal`):后台播放时刚放到桌面上的
    /// 歌词小组件,App 不必等到切歌或回到前台才去查桌面上的小组件、发布歌词。
    private func observeWidgetLyricsDemand() {
        NotificationCenter.default.addObserver(
            forName: .primuseWidgetLyricsDemand,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.widgetRequestedLyrics()
            }
        }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .primuseWidgetLyricsDemand, object: nil)
                }
            },
            WidgetLyricsDemandSignal.name as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func widgetRequestedLyrics() {
        // 歌本来就没有歌词时小组件每次刷新都会叫:几秒内只查一次。
        let now = Date()
        guard now.timeIntervalSince(lastWidgetLyricsDemandAt) >= 3 else { return }
        lastWidgetLyricsDemandAt = now
        refreshInstalledLyricsWidgetDemand(force: true)
    }

    private func resetSystemLyricsState() {
        systemLyricsLoadTask?.cancel()
        systemLyricsLoadTask = nil
        systemLyricsRetryTask?.cancel()
        systemLyricsRetryTask = nil
        systemLyricsLoadGeneration &+= 1
        systemLyricsEmptyResultCount = 0
        systemLyricsSongID = nil
        systemLyrics = []
        systemSynchronizedLyrics = []
        lastPublishedLockScreenLyricsPresentation = nil
        lockScreenLyricsCatchUpTask?.cancel()
        lockScreenLyricsCatchUpTask = nil
        lockScreenLyricsCatchUpToken &+= 1
        cancelCarTitleLyricsBoundary()
        pendingLockScreenLyricsPublish = false
        clearWidgetLyricsSnapshotIfNeeded()
        publishLyricsActivityProbe()
    }

    private func loadLyricsForSystemSurfacesIfNeeded(for song: Song?) {
        guard shouldLoadLyricsForSystemSurfaces,
              !isLiveRadio,
              let song else { return }
        guard systemLyricsLoadTask == nil,
              systemLyricsRetryTask == nil else { return }

        let expectedSongID = song.id
        let expectedGeneration = systemLyricsLoadGeneration
        let capturedSourceManager = sourceManager
        systemLyricsLoadTask = Task { @MainActor [weak self, capturedSourceManager] in
            let lyrics: [LyricLine]
            if song.sourceID == AppleMusicLibraryService.systemSourceID {
                if await MetadataAssetStore.shared.hasUserClearedLyrics(forSongID: song.id) {
                    // 用户清空过这首歌的歌词：锁屏、小组件也显示没有歌词。
                    lyrics = []
                } else if let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) {
                    lyrics = cached
                } else if let fetched = await AppServices.shared.appleMusicLibrary
                    .fetchLyrics(for: song), !fetched.isEmpty {
                    _ = await MetadataAssetStore.shared.cacheLyrics(
                        fetched,
                        forSongID: song.id,
                        force: true
                    )
                    lyrics = fetched
                } else {
                    lyrics = []
                }
            } else if let capturedSourceManager {
                lyrics = await LyricsLoader.loadForDisplay(
                    for: song,
                    sourceManager: capturedSourceManager
                )
            } else {
                lyrics = []
            }
            guard !Task.isCancelled,
                  let self,
                  self.systemLyricsLoadGeneration == expectedGeneration,
                  self.shouldLoadLyricsForSystemSurfaces,
                  !self.isLiveRadio,
                  self.currentSong?.id == expectedSongID else { return }

            self.systemLyricsLoadTask = nil
            self.systemLyricsSongID = expectedSongID
            self.systemLyrics = lyrics
            self.systemSynchronizedLyrics = NowPlayingLyricsMetadataPolicy
                .synchronizedLines(lyrics)
            plog("📜 system lyrics '\(song.title)' lines=\(lyrics.count) synchronized=\(self.systemSynchronizedLyrics.count) appleMusic=\(self.isAppleMusicMode) lockScreen=\(self.systemNowPlayingLyricsEnabled) widget=\(self.shouldPublishWidgetLyrics)")
            if lyrics.isEmpty {
                self.scheduleSystemLyricsRetryIfNeeded(
                    forSongID: expectedSongID,
                    generation: expectedGeneration
                )
            } else {
                self.systemLyricsEmptyResultCount = 0
            }
            self.publishLockScreenLyricsIfNeeded()
            self.publishWidgetLyricsIfNeeded()
        }
    }

    private func scheduleSystemLyricsRetryIfNeeded(
        forSongID songID: String,
        generation: UInt64
    ) {
        systemLyricsEmptyResultCount += 1
        guard let delay = NowPlayingLyricsLoadRetryPolicy.delay(
            afterEmptyResultCount: systemLyricsEmptyResultCount,
            hasDemand: shouldLoadLyricsForSystemSurfaces,
            isLiveStream: isLiveRadio
        ) else { return }

        systemLyricsRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self,
                  self.systemLyricsLoadGeneration == generation,
                  self.shouldLoadLyricsForSystemSurfaces,
                  !self.isLiveRadio,
                  self.currentSong?.id == songID else { return }
            self.systemLyricsRetryTask = nil
            self.systemLyricsSongID = nil
            self.systemLyrics = []
            self.systemSynchronizedLyrics = []
            self.loadLyricsForSystemSurfacesIfNeeded(for: self.currentSong)
        }
    }

    func retryEmptySystemLyricsAfterForegroundingIfNeeded() {
        guard shouldLoadLyricsForSystemSurfaces,
              !isLiveRadio,
              systemLyricsLoadTask == nil,
              systemLyricsRetryTask == nil,
              let song = currentSong,
              systemLyricsSongID == song.id,
              systemLyrics.isEmpty else { return }

        systemLyricsEmptyResultCount = 0
        systemLyricsSongID = nil
        loadLyricsForSystemSurfacesIfNeeded(for: song)
    }

    func lockScreenLyricsPresentation(at playbackTime: TimeInterval? = nil) -> NowPlayingLyricsMetadataPresentation {
        if let presentation = audiobookNowPlayingPresentation { return presentation }
        guard let song = currentSong else {
            return NowPlayingLyricsMetadataPresentation(title: "", artist: "", lyricLineID: nil)
        }
        let lyrics = systemLyricsSongID == song.id ? systemSynchronizedLyrics : []
        let carTitle = publishesCarTitleLyrics
        return NowPlayingLyricsMetadataPolicy.presentation(
            canonicalTitle: song.title,
            artistName: displayedArtistName(for: song),
            synchronizedLyrics: lyrics,
            playbackTime: playbackTime ?? systemLyricsPlaybackTime(),
            isEnabled: systemNowPlayingLyricsEnabled,
            isLiveStream: isLiveRadio,
            prefersStableTitle: shouldForceAudioOnly && CarPlaySettingsStore.shared.configuration.lyricsPosition != .title,
            lookahead: carTitle ? carTitleLyricsLookahead : 0
        )
    }

    /// CarPlay 或车载线路用主标题显示歌词。这种模式逐行立即发布, 按下一行时间
    /// 精确定时, 并提前一点发布抵消车机的显示延迟。
    var publishesCarTitleLyrics: Bool {
        shouldForceAudioOnly && CarPlaySettingsStore.shared.configuration.lyricsPosition == .title
    }

    /// 系统播放信息里的时间按这个倍速走; 系统音频播放器不变速。
    private var systemNowPlayingClockRate: Double {
        let rate = isSystemAudioPlaybackActive ? 1 : Double(requestedPlaybackRate)
        return rate.isFinite && rate > 0 ? rate : 1
    }

    /// 两次 0.5 秒采样之间的播放位置, 按倍速外推。歌词边界定时器到点时
    /// `currentTime` 还是上一拍的值, 换行判断和发布的进度都用它。
    func systemLyricsPlaybackTime(at date: Date = Date()) -> TimeInterval {
        guard publishesCarTitleLyrics, !isLiveRadio, !currentItemIsAudiobook else { return currentTime }
        return interpolatedTime(at: date, rate: systemNowPlayingClockRate)
    }

    /// 本地引擎的时钟是渲染位置, 声音还要过输出缓冲和线路才出来, 这段已经
    /// 替显示延迟抵掉一部分; 系统播放器、Apple Music 和投放给的是出声位置。
    var carTitleLyricsLookahead: TimeInterval {
        let usesRenderClock = !isSystemMediaPlaybackActive && !isAppleMusicMode && !isCastingMode
        return CarPlayLyricsTimingPolicy.lookahead(
            audioOutputDelay: usesRenderClock ? audioSessionOutputDelay : 0
        )
    }

    private func refreshAudioSessionOutputDelay() {
        let session = AVAudioSession.sharedInstance()
        audioSessionOutputDelay = session.outputLatency + session.ioBufferDuration
    }

    private func publishLockScreenLyricsIfNeeded() {
        publishLyricsActivityProbe()
        defer { scheduleCarTitleLyricsBoundary() }
        guard systemNowPlayingLyricsEnabled,
              !isLiveRadio,
              systemLyricsSongID == currentSong?.id,
              !systemLyrics.isEmpty else { return }

        let presentation = lockScreenLyricsPresentation()
        let lineChanged = presentation != lastPublishedLockScreenLyricsPresentation
        guard lineChanged || pendingLockScreenLyricsPublish else { return }

        // 车载主标题换行立即发布，避免短句被限流合并；其余系统歌词继续限流。
        let publishesCarTitle = publishesCarTitleLyrics
        let now = Date()
        guard publishesCarTitle || NowPlayingLyricsPublishPolicy.shouldPublish(
            lastPublishedAt: lastLockScreenLyricsPublishAt,
            now: now,
            lineChanged: true
        ) else {
            pendingLockScreenLyricsPublish = true
            scheduleLockScreenLyricsCatchUp(
                after: NowPlayingLyricsPublishPolicy.delayUntilNextPublish(
                    lastPublishedAt: lastLockScreenLyricsPublishAt,
                    now: now
                )
            )
            return
        }
        updateNowPlayingInfo(lyricsLineOnly: true)
    }

    /// 播放时 0.5 秒的时钟 tick 通常会先把补发做掉; 暂停、路由切换等没有
    /// tick 的场景靠这个一次性任务保证当前歌词行仍然会被发布出去。
    private func scheduleLockScreenLyricsCatchUp(after delay: TimeInterval) {
        guard lockScreenLyricsCatchUpTask == nil else { return }
        lockScreenLyricsCatchUpToken &+= 1
        let token = lockScreenLyricsCatchUpToken
        lockScreenLyricsCatchUpTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard let self else { return }
            // 取消后的 sleep 会立刻返回, 但这一段要等到之后的某个主 actor
            // 轮次才执行; 那时句柄可能已经属于新一次调度, 清空它会让单飞
            // 不变量失效并允许重复补发。
            guard self.lockScreenLyricsCatchUpToken == token else { return }
            self.lockScreenLyricsCatchUpTask = nil
            guard !Task.isCancelled else { return }
            self.publishLockScreenLyricsIfNeeded()
        }
    }

    /// 车机主标题在下一行(含提前量)到点时就发布, 不等 0.5 秒一拍的时钟采样。
    /// 每次采样、拖动、换行后重算; 暂停、缓冲、采样过期或没有下一行时撤销。
    private func scheduleCarTitleLyricsBoundary() {
        let now = Date()
        guard publishesCarTitleLyrics,
              !isLiveRadio,
              !currentItemIsAudiobook,
              isPlaying,
              !isLoading,
              remotePlaybackBufferingStartedAt == nil,
              now.timeIntervalSince(currentTimeAnchor) < PlaybackClockFreezePolicy.maximumExtrapolation,
              let song = currentSong,
              systemLyricsSongID == song.id else {
            cancelCarTitleLyricsBoundary()
            return
        }
        let position = systemLyricsPlaybackTime(at: now)
        guard let changeTime = CarPlayLyricsTimingPolicy.nextChangeTime(
                  in: systemSynchronizedLyrics,
                  after: position,
                  lookahead: carTitleLyricsLookahead
              ),
              duration <= 0 || changeTime < duration,
              let delay = CarPlayLyricsTimingPolicy.delay(
                  until: changeTime,
                  from: position,
                  rate: systemNowPlayingClockRate
              ) else {
            cancelCarTitleLyricsBoundary()
            return
        }
        let fireDate = now.addingTimeInterval(delay)
        // 每拍采样只带来几毫秒抖动, 沿用已排好的任务, 不必每 0.5 秒重建。
        if carTitleLyricsBoundaryTask != nil,
           let scheduled = carTitleLyricsBoundaryFireDate,
           abs(scheduled.timeIntervalSince(fireDate)) < 0.015 {
            return
        }
        cancelCarTitleLyricsBoundary()
        let token = carTitleLyricsBoundaryToken
        carTitleLyricsBoundaryFireDate = fireDate
        carTitleLyricsBoundaryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(5))
            guard let self, self.carTitleLyricsBoundaryToken == token else { return }
            self.carTitleLyricsBoundaryTask = nil
            self.carTitleLyricsBoundaryFireDate = nil
            guard !Task.isCancelled else { return }
            self.publishLockScreenLyricsIfNeeded()
        }
    }

    private func cancelCarTitleLyricsBoundary() {
        carTitleLyricsBoundaryToken &+= 1
        carTitleLyricsBoundaryTask?.cancel()
        carTitleLyricsBoundaryTask = nil
        carTitleLyricsBoundaryFireDate = nil
    }

    func publishLyricsActivityProbe() {
        #if DEBUG
        guard LyricsLiveActivityService.isProbeEnabled else { return }
        guard let song = currentSong, !isLiveRadio, !isAtTrackEnd else {
            LyricsLiveActivityService.shared.publish(nil)
            return
        }
        let presentation = NowPlayingLyricsMetadataPolicy.presentation(
            canonicalTitle: song.title,
            artistName: displayedArtistName(for: song),
            lyrics: systemLyricsSongID == song.id ? systemLyrics : [],
            playbackTime: currentTime,
            isEnabled: true,
            isLiveStream: false
        )
        LyricsLiveActivityService.shared.publish(.init(
            songID: String(song.id.prefix(120)),
            title: String(song.title.prefix(120)),
            artist: String((displayedArtistName(for: song) ?? "").prefix(120)),
            lyric: presentation.lyricLineID == nil ? "" : String(presentation.title.prefix(200)),
            isPlaying: isPlaybackActuallyActive
        ))
        #endif
    }

    private func observeLockScreenLyricsChanges() {
        let center = NotificationCenter.default
        center.addObserver(
            forName: .primuseLyricsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let songID = notification.object as? String else { return }
            Task { @MainActor [weak self] in
                self?.reloadSystemLyricsIfCurrent(songID: songID)
            }
        }
        center.addObserver(
            forName: .primuseLyricsDidCache,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let songID = notification.userInfo?["songID"] as? String else { return }
            Task { @MainActor [weak self] in
                self?.reloadSystemLyricsIfCurrent(songID: songID)
            }
        }
    }

    private func reloadSystemLyricsIfCurrent(songID: String) {
        guard shouldLoadLyricsForSystemSurfaces,
              currentSong?.id == songID else { return }
        resetSystemLyricsState()
        updateNowPlayingInfo()
        loadLyricsForSystemSurfacesIfNeeded(for: currentSong)
    }

    private func refreshSmallLyricsWidgetOnLineChange() {
        guard hasInstalledSmallLyricsWidget, shouldForceAudioOnly, isPlaying, !isLoading,
              !systemSynchronizedLyrics.isEmpty, let window = publishedWidgetLyricsRange else { return }
        let index = LyricPlaybackPositionPolicy.activeLineIndex(in: systemLyrics, at: currentTime, lookahead: 0)
        guard index != lastSmallWidgetLyricIndex else { return }
        guard widgetLyricsSharingEnabled else {
            hasInstalledSmallLyricsWidget = false
            clearWidgetLyricsSnapshotIfNeeded()
            return
        }
        if let index, !window.contains(index) || (index == window.upperBound - 1 && window.upperBound < systemLyrics.count) {
            publishWidgetLyricsIfNeeded()
            return
        }
        lastSmallWidgetLyricIndex = index
        // CarPlay can coalesce the precomputed timeline down to one entry per minute.
        // The extension can select the current line from the snapshot already on disk.
        WidgetCenter.shared.reloadTimelines(ofKind: "LyricsWidget")
    }

    func publishWidgetLyricsIfNeeded(coverImageName: String? = nil) {
        guard shouldPublishWidgetLyrics, !isLiveRadio else {
            clearWidgetLyricsSnapshotIfNeeded()
            return
        }
        guard let song = currentSong,
              systemLyricsSongID == song.id,
              !systemLyrics.isEmpty else {
            clearWidgetLyricsSnapshotIfNeeded()
            return
        }

        let sampledAt = Date()
        let rate = systemNowPlayingClockRate
        let isActivelyPlaying = isPlaybackActuallyActive
        let position = isActivelyPlaying ? interpolatedTime(at: sampledAt, rate: rate) : max(0, currentTime)
        // 有声书整本的文字稿上万行:小组件只看当前这句前后,只写这一段,
        // 不然每次刷新都要把整份文稿编码进共享的 UserDefaults(#420)。
        let window = Self.widgetLyricsWindow(in: systemLyrics, at: position)
        let windowLines = window.count == systemLyrics.count ? systemLyrics : Array(systemLyrics[window])
        let widgetLines = windowLines.map {
            WidgetLyricLine(time: $0.timestamp, text: $0.text)
        }
        let anchor = WidgetLyricsPresentationPolicy.anchorIndex(
            for: position,
            in: widgetLines
        )
        let playback = PlaybackState.load()
        let resolvedCoverName = coverImageName
            ?? (playback?.currentSongID == song.id ? playback?.coverImageName : nil)
        let direction = LyricWritingDirectionPolicy.resolve(in: windowLines)
        let signature = [
            song.id,
            song.title,
            displayedArtistName(for: song) ?? "",
            resolvedCoverName ?? "",
            String(anchor),
            String((position * 2).rounded().finiteInt()),
            String(rate),
            isActivelyPlaying ? "1" : "0",
            direction.rawValue,
            String(widgetLines.count),
            String(widgetLines.last?.time ?? 0),
        ].joined(separator: "|")
        guard signature != lastPublishedWidgetLyricsSignature else { return }

        LyricsSnapshot(
            songID: song.id,
            title: song.title,
            artist: displayedArtistName(for: song) ?? "",
            coverImageName: resolvedCoverName,
            lines: widgetLines,
            anchorIndex: anchor,
            playbackPosition: position,
            playbackRate: rate,
            isPlaying: isActivelyPlaying,
            writingDirection: direction,
            updatedAt: sampledAt
        ).save()
        lastPublishedWidgetLyricsSignature = signature
        publishedWidgetLyricsRange = window
        lastSmallWidgetLyricIndex = LyricPlaybackPositionPolicy.activeLineIndex(in: systemLyrics, at: position, lookahead: 0)
        WidgetCenter.shared.reloadTimelines(ofKind: "LyricsWidget")
        WidgetCenter.shared.reloadTimelines(ofKind: "NowPlayingWidget")
        WidgetCenter.shared.reloadTimelines(ofKind: "NowPlayingClassicWidget")
    }

    /// 写给小组件的那一段歌词:行数不多时整份;很长时从当前句往前 40 行、往后 200 行,
    /// 够小组件一条时间线往后排的几句。
    private nonisolated static func widgetLyricsWindow(in lines: [LyricLine], at position: TimeInterval) -> Range<Int> {
        let limit = 600
        guard lines.count > limit else { return lines.indices }
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].timestamp <= position { low = mid + 1 } else { high = mid }
        }
        let start = max(0, low - 1 - 40)
        let end = min(lines.count, start + 240)
        return start..<end
    }

    private func clearWidgetLyricsSnapshotIfNeeded() {
        lastPublishedWidgetLyricsSignature = nil
        publishedWidgetLyricsRange = nil
        lastSmallWidgetLyricIndex = nil
        guard LyricsSnapshot.load() != nil else { return }
        LyricsSnapshot.clear()
        WidgetCenter.shared.reloadTimelines(ofKind: "LyricsWidget")
        WidgetCenter.shared.reloadTimelines(ofKind: "NowPlayingWidget")
        WidgetCenter.shared.reloadTimelines(ofKind: "NowPlayingClassicWidget")
    }
    #endif

    /// Tracks which song last started an artwork lookup to avoid redundant IO.
    var lastArtworkSongID: String?

    /// Identifies the song that owns the artwork currently published to the
    /// system. It must match `currentSong` before metadata refreshes can carry
    /// that image forward.
    var publishedArtworkSongID: String?
    let lockScreenMotionArtworkPublisher = LockScreenMotionArtworkPublisher()

    /// 解码并降采样后的系统封面内存缓存(songID → artwork)。蓝牙 AVRCP
    /// 车机只在曲目元数据变化的那一刻采样一次封面, 异步补发的图不会被
    /// 重新拉取; 只有切歌后的第一份 nowPlayingInfo 快照就带上新歌封面,
    /// 车机才能显示。命中该缓存即可同步做到, 冷路径仍走异步加载回填。
    let nowPlayingArtworkCache: NSCache<NSString, MPMediaItemArtwork> = {
        let cache = NSCache<NSString, MPMediaItemArtwork>()
        cache.countLimit = 8
        cache.totalCostLimit = 24 * 1_024 * 1_024
        return cache
    }()

    /// 最近一次发布给 MediaRemote 的完整 nowPlayingInfo 快照及其身份。歌词
    /// 行推进时直接在这份字典上改标题/副标题与进度, 其余键(尤其是封面)原样
    /// 复用, 避免每行都重建字典并让系统重新序列化封面位图。
    @ObservationIgnored var cachedNowPlayingInfo: [String: Any]?
    /// 诊断日志:上一次记下整份「正在播放」快照的歌和时刻(换歌或隔一分钟才再记)。
    @ObservationIgnored var lastLoggedNowPlayingSongID: String?
    @ObservationIgnored var lastNowPlayingLogUptime: TimeInterval = 0
    @ObservationIgnored var cachedNowPlayingInfoKey: NowPlayingInfoSnapshotKey?
    /// 快照里当前携带的封面对象。它换成另一个实例时封面版本号才前进。
    @ObservationIgnored var cachedNowPlayingArtwork: MPMediaItemArtwork?
    @ObservationIgnored var nowPlayingArtworkRevision: Int = 0

    /// 正在预取封面的 songID, 防止对同一首歌重复启动预取任务。
    @ObservationIgnored var prefetchingArtworkSongID: String?

    /// 每首歌当前有效的系统封面加载票据。同曲重新刮削可能与先前的远程封面
    /// 请求重叠;只有最后一次请求可以回写内存缓存和 Now Playing,避免旧任务
    /// 在新封面发布后又把车机显示回滚。
    @ObservationIgnored var nowPlayingArtworkLoadTokens: [String: UUID] = [:]
    @ObservationIgnored var nowPlayingArtworkLoadTask: Task<Void, Never>?
    @ObservationIgnored var nowPlayingArtworkPrefetchTask: Task<Void, Never>?
    @ObservationIgnored var nowPlayingArtworkCacheObservation: AnyCancellable?

    /// 单调递增的封面刷新 token。当刮削回写完成、cache 失效但 coverArtFileName
    /// 字符串可能没变（hash deterministic）时, view 上的 onChange(coverRef) 不会
    /// 触发 reload, @State image 卡在旧 UIImage。CachedArtworkView 监听这个
    /// token, 任意 bump 都能强制三个封面位重新走 loadImage。
    var coverRevision: Int = 0

    @ObservationIgnored var lastWrittenRemoteCommandAvailability:
        RemoteCommandAvailability?

    /// Tracks the last cover written for the widget (song, and whether it was
    /// drawn as a whole book cover), to avoid redundant writes.
    var lastWidgetCoverKey: String?
    /// Coalesces repeated WidgetKit reload requests with identical content.
    var lastWidgetTimelineSignature: String?
    /// 「收听台」最近播放里每张专辑封面写的是哪一份封面(按专辑键),封面换了才重写。
    /// 不落盘:重启后每张专辑第一次放时重写一次。
    @ObservationIgnored var widgetAlbumCoverContents: [String: String] = [:]
    #if os(iOS)
    /// 小组件给当前这首 Apple Music 资料库歌取到的官方封面, 只留一首。
    @ObservationIgnored var widgetAppleMusicArtwork: (songID: String, data: Data)?
    /// 已经为它取过官方封面的那首。取不到时只按 `WidgetCoverPublishPolicy` 有限地重取几次。
    @ObservationIgnored var widgetAppleMusicArtworkRequestSongID: String?
    /// 这首取官方封面失败了几次。
    @ObservationIgnored var widgetAppleMusicArtworkFailures = 0
    #endif
}

extension AudioPlayerService {
    static let loadingIndicatorDelay: Duration = .milliseconds(400)
    static let trackEndStallSampleThreshold = 4
    static let boundaryStormWindow: TimeInterval = 10
    static let boundaryStormThreshold = 4
    static let maxConsecutiveFailureAdvances = 8

    /// Seconds of buffered audio we let drain before forcibly advancing
    /// after a mid-stream decode error. Without this cap, the ~100 buffers
    /// already scheduled to the playerNode play out for ~20s before
    /// `autoAdvanceAfterFailure` fires — looks like the player is frozen
    /// (most painfully on CarPlay where the user has no other UI to fall
    /// back to). 3s is enough that the user hears "this song stuttered"
    /// rather than a sudden cut, but short enough to feel responsive.
    private static let midStreamErrorGrace: TimeInterval = 3
    /// Target decoded PCM duration scheduled-but-not-yet-played on the player
    /// node. Counting buffers alone is unsafe: NativeAudioDecoder usually emits
    /// ~0.2s chunks, while FFmpeg DTS frames can be only ~10ms. Eight seconds of
    /// duration-based lookahead keeps realtime playback resilient when a large
    /// queue scroll, metadata scrape, or remote artwork load briefly delays the
    /// main-actor scheduling loop. The duration cap still bounds PCM residency.
    /// nonisolated: 解码泵的缓冲测量已经跑在主 actor 之外, 需要在那里读到它。
    nonisolated static let decodedAudioLookahead: TimeInterval = 8
    /// Duration alone is not a memory bound for multichannel/hi-res PCM.
    /// Keep ordinary stereo tracks at the duration watermark while capping
    /// unusually wide or high-rate formats to a predictable resident size.
    static let maxInFlightDecodedBytes = 32 * 1024 * 1024
    /// Hard cap for pathological tiny/invalid buffers. Duration remains the
    /// primary bound, so normal PCM residency stays around the lookahead window.
    static let maxInFlightDecodedBufferCount = 384
    static let decodedBufferEmptyThreshold: TimeInterval = 0.05
    static let requiredDecodedBufferUnhealthySamples = 3
    static let maxDecodedBufferRecoveryAttempts = 2
    static let decodedBufferRecoveryCooldown: TimeInterval = 8
    static let firstBufferTimeoutSeconds = 35
    private static let remoteFallbackFirstBufferTimeoutSeconds = 60
    static let dlnaSourceID = "dlna"

    private static let authorizedResumeVerificationAttemptLimit = 6

    /// 进度 timer 间隔 (秒)。同时作为 scrobble 的真实收听增量 —— 见下方 handleProgressTick。
    static let timeUpdateInterval: TimeInterval = 0.5
}

extension AudioPlayerService {
    var isLiveRadio: Bool { playbackKind == .liveRadio }
    var canSwitchRadioStation: Bool { isLiveRadio && radioStationOrder.count > 1 }
    var playbackCapabilities: PlaybackPresentationCapabilities {
        .capabilities(for: playbackKind)
    }

    private func refreshLoadingIndicator() {
        loadingIndicatorTask?.cancel()
        loadingIndicatorTask = nil
        guard isLoading else {
            if showsLoadingIndicator { showsLoadingIndicator = false }
            return
        }
        loadingIndicatorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.loadingIndicatorDelay)
            guard !Task.isCancelled, let self, self.isLoading else { return }
            self.showsLoadingIndicator = true
        }
    }

    var isSystemMediaPlaybackActive: Bool {
        isMusicVideoPlaybackActive || isSystemAudioPlaybackActive
    }

    var activeSystemMediaPlayer: AVPlayer? {
        isSystemAudioPlaybackActive ? systemAudioPlayer : musicVideoPlayer
    }

    func handoffPlaybackTimeSnapshot() -> TimeInterval {
        handoffCurrentTime
    }

    /// 在 `currentTime` 与下一次 0.5s 采样之间做线性外推，每次 currentTime
    /// 真实更新（didSet 重置 anchor）就跟引擎报告时间校准一次,不会累积漂移。
    func interpolatedTime(at date: Date = Date(), rate: Double = 1) -> TimeInterval {
        PlaybackClockFreezePolicy.frozenTime(
            cachedCurrentTime: currentTime,
            currentTimeAnchor: currentTimeAnchor,
            eventTime: date,
            isAdvancing: isPlaying && !isLoading && remotePlaybackBufferingStartedAt == nil,
            duration: duration,
            rate: rate
        )
    }
    /// Backward-compatible read-only view over the queue's songs.
    /// Internal callers and observers keep using `player.queue` —
    /// the @Observable macro tracks reads through `queueEntries`,
    /// so SwiftUI re-renders correctly when entries change.
    var queue: [Song] { queueEntries.map(\.song) }
    /// Queue metadata accessors for views that only need a count or one row.
    /// Avoid materializing a complete `[Song]` on every playback-time update.
    var queueCount: Int { queueEntries.count }
    /// Lets non-UI bridges skip materializing the complete queue until its
    /// rows or metadata have actually changed.
    var watchQueueSnapshotRevision: Int { queueSnapshotRevision }
    #if os(iOS)
    func makeWatchQueueDigestSnapshot(
        byteBudget: Int,
        perItemOverhead: Int,
        artistConfiguration: ArtistNameConfiguration = .defaultValue
    ) -> WatchQueueDigestSnapshot {
        let safeBudget = max(0, byteBudget)
        let safeOverhead = max(0, perItemOverhead)
        let expectedPrefixCount = min(queueEntries.count, safeBudget / 64)
        var songIDs: [String] = []
        var titles: [String] = []
        var artists: [String] = []
        songIDs.reserveCapacity(expectedPrefixCount)
        titles.reserveCapacity(expectedPrefixCount)
        artists.reserveCapacity(expectedPrefixCount)

        var hasher = Hasher()
        var retainedBytes = 0
        var acceptsMoreRows = safeBudget > 0
        for entry in queueEntries {
            let songID = entry.song.id
            let title = entry.song.title
            let artist = entry.song.displayArtistName(configuration: artistConfiguration) ?? ""
            hasher.combine(songID)
            hasher.combine(title)
            hasher.combine(artist)

            guard acceptsMoreRows else { continue }
            let rowBytes = songID.utf8.count + title.utf8.count
                + artist.utf8.count + safeOverhead
            guard retainedBytes + rowBytes < safeBudget else {
                acceptsMoreRows = false
                continue
            }
            songIDs.append(songID)
            titles.append(title)
            artists.append(artist)
            retainedBytes += rowBytes
        }

        return WatchQueueDigestSnapshot(
            songIDs: songIDs,
            titles: titles,
            artists: artists,
            totalCount: queueEntries.count,
            digest: hasher.finalize(),
            estimatedPayloadBytes: retainedBytes
        )
    }
    #endif
    func queuedSong(at index: Int) -> Song? {
        guard queueEntries.indices.contains(index) else { return nil }
        return queueEntries[index].song
    }
    var canRemoveUpcomingQueueEntries: Bool {
        !(isAppleMusicMode && !isPrimuseManagingAppleMusicQueue)
    }

    /// 这一首播完时停住、不接着放下一首的几种情况变了:停住时先把已经备好的下一首放掉,免得 gapless
    /// 或淡入淡出抢先接过去;放开时重新准备下一首。
    private func queueEndHoldDidChange(wasHolding: Bool) {
        synchronizeAppleMusicQueue()
        if holdsQueueAtCurrentTrackEnd {
            cancelPreparedQueueSuccessor()
        } else if wasHolding {
            prefetchNextSong()
        }
    }

    /// 当前 currentSong 是不是由 MusicKit 播放的 Apple Music 来源 ── 一切跨 player
    /// 路由 (next / previous / seek / togglePlayPause / 进度 / queue / repeat / shuffle)
    /// 都通过这个 flag 走系统侧 ApplicationMusicPlayer, 让 NowPlayingView 一份
    /// 实现两套播放器通吃。Primuse 自己播放的导入文件不算。
    var isAppleMusicMode: Bool {
        guard let song = currentSong else { return false }
        return song.sourceID == AppleMusicLibraryService.systemSourceID
            && song.id != appleMusicImportedFilePlaybackSongID
    }

    var isCastingMode: Bool { castingRenderer != nil }
    var isPlaybackActuallyActive: Bool {
        if isLiveRadio || isAppleMusicMode || isCastingMode || isSystemMediaPlaybackActive {
            return isPlaying
        }
        return isPlaying && audioEngine.isActuallyPlaying
    }
    var isRemotePlaybackBuffering: Bool {
        remotePlaybackBufferingStartedAt != nil && isPlaying
            && interruptionResumePolicy.playbackIsIntended
    }
    /// Buffering retains the user's play intent, so Pause remains available
    /// while the audio node and the system playback clock are stopped.
    var isPlaybackActive: Bool { isPlaybackActuallyActive || isRemotePlaybackBuffering }
    /// The current item is read from its source over the network, not from a
    /// file already on this device. Background transfers yield to it.
    var currentItemStreamsFromNetwork: Bool {
        guard let song = currentSong,
              !isLiveRadio, !isAppleMusicMode, !isCastingMode else { return false }
        switch activeDecoderKind {
        case .cloudStream, .httpStream, .streaming:
            return sourceManager?.cachedURL(for: song) == nil
        default:
            return false
        }
    }
    struct MusicVideoSeekActivityEvidence {
        let itemID: String
        let playID: UUID
        let observerGeneration: UInt64
    }

    var canPlayMusicVideo: Bool {
        guard let song = currentSong,
              song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return false
        }
        return !isLiveRadio && !isAppleMusicMode && !isCastingMode && !shouldForceAudioOnly
    }

    private var shouldForceAudioOnly: Bool {
        #if os(iOS)
        return isCarPlaySceneActive || isCarAudioRouteConnected
        #else
        return false
        #endif
    }

    /// 这条视频能不能只放声音:音频管线打得开的容器才行(`SpokenWordVideoPolicy`)。
    func spokenWordVideoSupportsAudioOnly(_ song: Song) -> Bool {
        guard let mvPath = song.mvPath, !mvPath.isEmpty else { return false }
        return PodcastPlaybackSong.hasSeparateVideo(song)
            || SpokenWordVideoPolicy.supportsAudioOnly(path: mvPath, fallbackExtension: song.fileFormat.rawValue)
    }

    /// 这一条开播时走视频管线(AVPlayer 放画面)还是音频管线。音乐 MV 照旧,有声内容的视频听播放页上的选择。
    func usesVideoPipeline(for song: Song) -> Bool {
        if song.cueStartTime != nil || song.cueEndTime != nil || song.appliedPlaybackRange != nil || embeddedKaraokeFile?.songID == song.id { return false }
        guard let mvPath = song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !mvPath.isEmpty else { return false }
        return SpokenWordVideoPolicy.usesVideoPipeline(
            isStandaloneVideo: song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song),
            hasSidecarVideo: !song.isStandaloneMusicVideo && !PodcastPlaybackSong.isVideoEpisode(song),
            isSpokenWord: SpokenWordStore.shared.isSpokenWord(song),
            showsSpokenWordVideo: showsSpokenWordVideo,
            musicVideoModeEnabled: isMusicVideoModeEnabled,
            forcesAudioOnly: shouldForceAudioOnly,
            supportsAudioOnly: spokenWordVideoSupportsAudioOnly(song),
            videoFailed: spokenWordVideoFailedSongID == song.id
        )
    }

    /// 播放页上给不给「显示视频 / 只听声音」。
    var offersSpokenWordVideoToggle: Bool {
        guard let song = currentSong, currentItemIsSpokenWord, !isLiveRadio, !isAppleMusicMode else { return false }
        return SpokenWordVideoPolicy.offersToggle(
            isStandaloneVideo: song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song),
            isSpokenWord: true,
            supportsAudioOnly: spokenWordVideoSupportsAudioOnly(song),
            forcesAudioOnly: shouldForceAudioOnly,
            isCasting: isCastingMode
        )
    }

    /// 播放页那颗键现在该说「只听声音」(画面开着)还是「显示视频」。
    var isSpokenWordVideoShown: Bool {
        isMusicVideoPlaybackActive && musicVideoPlayer != nil
    }

    /// 播放页上点了「显示视频 / 只听声音」。记下选择,这一条马上换管线、从现在的位置接着:
    /// 放着的照放;停着切到只听声音就收起画面、原地备好音频;停着要看画面就从这里接着放。
    func setShowsSpokenWordVideo(_ shows: Bool) {
        showsSpokenWordVideo = shows
        UserDefaults.standard.set(shows, forKey: SpokenWordVideoPolicy.preferenceKey)
        guard let song = currentSong else { return }
        if spokenWordVideoFailedSongID == song.id { spokenWordVideoFailedSongID = nil }
        guard offersSpokenWordVideoToggle, usesVideoPipeline(for: song) != isMusicVideoPlaybackActive else { return }
        if isPlaying || isLoading {
            let position = currentTime
            Task { await replayCurrentSpokenWordItem(at: position) }
        } else if isMusicVideoPlaybackActive {
            Task { await replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: true) }
        } else {
            resume()
        }
    }

    /// 有声视频换管线(放画面 ⇄ 只放声音):同一条从 `position` 重开,开在那儿,不先放开头再跳。
    private func replayCurrentSpokenWordItem(at position: TimeInterval) async {
        guard let song = currentSong else { return }
        rememberSpokenWordPosition(force: true)
        pendingSpokenWordSeekOverride = (song.id, position)
        pendingSpokenWordResumeSongID = song.id
        await play(song: song)
    }

    #if os(iOS)
    private static func isCarAudioRouteActive() -> Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { output in
            output.portType == .carAudio
        }
    }

    private static func currentOutputPortTypes() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs
            .map { $0.portType.rawValue }
            .joined(separator: ",")
    }

    /// 在手机上打开 App 时车机已经连着:启动那一刻会话还没激活,读到的路由可能不是车机,
    /// 之后路由没变也就没有路由变化通知,车机场景又要等用户在车机上点进来才连。会话激活、
    /// 回到前台时各重取一次,别让锁屏那套标题歌词一直留在车机上。
    func resampleCarAudioRoute(reason: String) {
        let wasConnected = isCarAudioRouteConnected
        isCarAudioRouteConnected = Self.isCarAudioRouteActive()
        guard wasConnected != isCarAudioRouteConnected else { return }
        plog("🚗 car audio route resampled reason=\(reason) carAudio=\(isCarAudioRouteConnected) scene=\(isCarPlaySceneActive) outputs=[\(Self.currentOutputPortTypes())]")
        refreshAudioSessionOutputDelay()
        refreshSystemLyricsPresentation()
    }
    #endif

    // MARK: - Decoder Tracking (for seek)
    /// Tracks which decoder pipeline produced the currently-playing audio
    /// stream so seek/crossfade/recovery can reproduce the exact same path.
    /// `cloudStream` means SFBAudio decoding from a `CloudPlaybackSource`
    /// `InputSource` (Range-fetch + sparse cache). Seeking that path
    /// requires building a NEW `InputSource` — feeding the
    /// `primuse-stream://` URL to SFB's URL-based opener fails because
    /// the scheme isn't registered with the file system.
    enum DecoderKind: Sendable, Equatable { case native, ffmpeg, streaming, httpStream, cloudStream, assetReader }
    struct CommittedCrossfade {
        let attemptID: UUID
        let playID: UUID
        let song: Song
        let url: URL
        let decoderKind: DecoderKind
        /// 提交交叉淡入时正在播放的那一首的 playID。ramp 结束前它仍然拥有
        /// primary 节点, 解码泵靠它判断自己还能不能继续投递。
        let outgoingPlayID: UUID
        /// 下一首的稳态音量(回放增益换算后的线性值, 没有标签就是 1)。
        /// ramp 直接淡入到这个值, 换节点时原样交给 primary。
        let programVolume: Float
        /// The incoming node may already hold the song's final buffer before the ramp ends.
        var pendingGaplessBoundary: GaplessTransitionState?
    }
    enum CrossfadeCompletionMode: Equatable {
        case activePlayback
        case preserveCachedProgress
    }
    /// Which queue neighbour a crossfade attempt is heading for. The automatic
    /// boundary follows repeat and shuffle exactly like track end; a manual
    /// skip uses the traversal of the hard-cut `next()` / `previous()`, so the
    /// blended skip and the cut always land on the same song.
    enum CrossfadeSuccessorRule: Equatable {
        case automatic
        case manualNext
        case manualPrevious
    }
    /// A manual skip whose neighbour is still being prepared. Until it commits
    /// the queue position has not moved, so a second skip has to account for
    /// this one before it looks for its own neighbour.
    struct PendingManualSkipCrossfade {
        let attemptID: UUID
        let target: QueueTraversalTarget
        let queueGeneration: Int
    }
    var isSleepTimerActive: Bool {
        sleepTimerEndDate != nil || sleepStopAfterSongID != nil || sleepStopAfterChapter != nil
            || sleepStopAfterBook != nil || selectedChapterSleep != nil
    }
    var spokenWordChapters: [MediaChapter] {
        get {
            if let id = currentSong?.id, let chapters = library?.generatedChapters(for: id) { return chapters }
            return originalSpokenWordChapters
        }
        set { originalSpokenWordChapters = newValue }
    }

    func requestLyricsJump(songID: String, snippet: String) {
        pendingLyricsJump = (songID, snippet)
    }

    func clearPendingLyricsJump() {
        pendingLyricsJump = nil
    }
    struct ActiveStreamingDownloadPreparation {
        let id: UUID
        let song: Song
        let control: StreamingDownloadSessionControl
    }
    private struct StreamingDownloadRetirement {
        let id: UUID
        /// 退役任务收尾时要 finalize 的曲目。finalizeStreamingSession 是按
        /// .partial 路径定位会话的, 所以重新播放同一首之前必须先等它跑完。
        let songID: String
        let task: Task<Void, Never>
    }
    struct ActiveGaplessFeed {
        let playID: UUID
        let transition: GaplessTransitionState
    }
    private struct SmartMixPlatformAnalysisTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    private func logPlayStage(_ stage: String, playID id: UUID) {
        guard let timeline = playStartTimeline, timeline.playID == id else { return }
        let elapsed = Int(((ProcessInfo.processInfo.systemUptime - timeline.startedAt) * 1000).rounded())
        plog("⏱️ play \(id.uuidString.prefix(8)) \(stage) +\(elapsed)ms")
    }

    /// `logPlayStage` for a stage the decoder reaches off the main actor.
    private func offMainPlayStageLogger(_ stage: String, playID id: UUID) -> (@Sendable () -> Void)? {
        guard let timeline = playStartTimeline, timeline.playID == id else { return nil }
        let startedAt = timeline.startedAt
        let label = String(id.uuidString.prefix(8))
        return {
            let elapsed = Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1000).rounded())
            plog("⏱️ play \(label) \(stage) +\(elapsed)ms")
        }
    }
    struct ConfigurationRecoveryActivityEvidence {
        let itemID: String
        var rebuildPlayID: UUID?
    }

    nonisolated static func decodedBufferDuration(_ buffer: AVAudioPCMBuffer) -> TimeInterval {
        let sampleRate = buffer.format.sampleRate
        guard sampleRate.isFinite, sampleRate > 0, buffer.frameLength > 0 else {
            // Preserve the old 16-buffer behavior when a decoder reports an
            // unusable format rather than letting hundreds of buffers queue.
            return decodedAudioLookahead / 16
        }
        return Double(buffer.frameLength) / sampleRate
    }

    nonisolated static func decodedBufferByteCount(_ buffer: AVAudioPCMBuffer) -> Int {
        let audioBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let reportedBytes = audioBuffers.reduce(into: 0) {
            $0 += Int($1.mDataByteSize)
        }
        if reportedBytes > 0 { return reportedBytes }

        // Some decoder/converter combinations leave mDataByteSize at zero
        // even though frameLength is valid. Preserve the byte watermark by
        // deriving the PCM footprint from the stream description instead of
        // silently falling back to duration-only admission.
        let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
        return Int(buffer.frameLength) * bytesPerFrame * max(1, audioBuffers.count)
    }

    func scheduleTrackedDecodedBuffer(
        _ buffer: AVAudioPCMBuffer,
        onCrossfadeNode: Bool = false,
        gate: DecodedBufferGate
    ) async {
        let bufferedDuration = Self.decodedBufferDuration(buffer)
        let bufferedByteCount = Self.decodedBufferByteCount(buffer)
        await gate.acquire(
            duration: bufferedDuration,
            byteCount: bufferedByteCount
        )
        guard !Task.isCancelled else { return }

        let completion: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { _ in
            gate.release(
                duration: bufferedDuration,
                byteCount: bufferedByteCount
            )
        }
        if onCrossfadeNode {
            audioEngine.scheduleCrossfadeBuffer(
                buffer,
                completionCallbackType: .dataPlayedBack,
                completionHandler: completion
            )
        } else {
            audioEngine.scheduleBuffer(
                buffer,
                completionCallbackType: .dataPlayedBack,
                completionHandler: completion
            )
        }
    }

    private struct PlaybackMetadataIdentity: Hashable, Sendable {
        let songID: String
        let sourceID: String
        let filePath: String
        let revision: String?
        let fileSize: Int64

        init(_ song: Song) {
            songID = song.id
            sourceID = song.sourceID
            filePath = song.filePath
            revision = song.revision
            fileSize = song.fileSize
        }
    }

    func configurePlaybackMetadataBackfill(
        _ service: MetadataBackfillService,
        sourceType: @escaping (String) -> MusicSourceType?
    ) {
        playbackMetadataBackfill = service
        playbackMetadataSourceType = sourceType
        if isPlaying && !isLoading {
            schedulePlaybackMetadataReadIfNeeded()
        }
    }

    private func playbackMetadataSongDidChange(from oldSong: Song?, to newSong: Song?) {
        if let inspection = embeddedMediaInspection, newSong.map({ EmbeddedMediaTrackInventory.sameMediaFile($0, inspection.song) }) != true {
            inspection.task.cancel()
            embeddedMediaInspection = nil
        }
        if let newSong, oldSong?.id != newSong.id {
            playbackMetadataBackfill?.verifyVisibleLocalFile?(newSong)
        }
        let oldIdentity = oldSong.map(PlaybackMetadataIdentity.init)
        let newIdentity = newSong.map(PlaybackMetadataIdentity.init)
        if playbackFLACArtworkIdentity != newIdentity {
            playbackFLACArtworkTask?.cancel()
            playbackFLACArtworkTask = nil
            playbackFLACArtworkIdentity = nil
        }
        if oldIdentity != newIdentity, let oldIdentity {
            playbackMetadataFailureCounts[oldIdentity] = nil
        }
        if playbackMetadataTaskIdentity != nil,
           playbackMetadataTaskIdentity != newIdentity {
            cancelPlaybackMetadataRead()
        }
    }

    private func preparePlaybackMetadataSelection(for song: Song) {
        let identity = PlaybackMetadataIdentity(song)
        if currentSong.map(PlaybackMetadataIdentity.init) != identity
            || (!isPlaying && !isLoading) {
            playbackMetadataFailureCounts[identity] = nil
            playbackFLACArtworkTask?.cancel()
            playbackFLACArtworkTask = nil
            playbackFLACArtworkIdentity = nil
        }
        if playbackMetadataTaskIdentity != nil,
           playbackMetadataTaskIdentity != identity {
            cancelPlaybackMetadataRead()
        }
    }

    private func cancelPlaybackMetadataRead() {
        playbackMetadataTask?.cancel()
        playbackMetadataTask = nil
        playbackMetadataTaskIdentity = nil
        playbackMetadataTaskToken = nil
    }

    func schedulePlaybackFLACArtworkIfNeeded() {
        guard isPlaying, !isLoading, let song = currentSong, song.fileFormat == .flac,
              song.coverArtFileName?.isEmpty ?? true, !song.isCueTrack, !song.isStreamDescriptor,
              let service = playbackMetadataBackfill,
              playbackMetadataSourceType?(song.sourceID)?.supportsEmbeddedMetadataBackfill == true else { return }
        let identity = PlaybackMetadataIdentity(song)
        guard playbackFLACArtworkIdentity != identity else { return }
        playbackFLACArtworkIdentity = identity
        let tagRead = playbackMetadataTask
        playbackFLACArtworkTask = Task(priority: .utility) {
            await tagRead?.value
            guard !Task.isCancelled else { return }
            await service.loadFLACArtworkForPlayback(for: song)
        }
    }

    private func schedulePlaybackMetadataReadIfNeeded() {
        defer { inspectPlaybackMediaTracksIfNeeded() }
        guard let song = currentSong,
              let service = playbackMetadataBackfill,
              let sourceType = playbackMetadataSourceType?(song.sourceID) else {
            return
        }
        let identity = PlaybackMetadataIdentity(song)
        // 普通播放标签检查只用于 WebDAV。网盘文件也能按 FLAC 块头恢复当前歌曲封面。
        defer { schedulePlaybackFLACArtworkIfNeeded() }
        let isAlreadyReading = playbackMetadataTaskIdentity == identity
            || service.isRereadingTags(songID: song.id)
        let hasMissingMetadata = service.needsPlaybackTagRead(
            songID: song.id,
            expectedSourceID: song.sourceID
        )
        let failedAttemptCount = playbackMetadataFailureCounts[identity] ?? 0
        guard PlaybackMetadataBackfillPolicy.shouldStart(
            sourceType: sourceType,
            hasMissingMetadata: hasMissingMetadata,
            isCueTrack: song.isCueTrack,
            isStreamDescriptor: song.isStreamDescriptor,
            isAlreadyReading: isAlreadyReading,
            completedForCurrentFile: false,
            failedAttemptCount: failedAttemptCount
        ) else {
            return
        }

        let token = UUID()
        playbackMetadataTaskIdentity = identity
        playbackMetadataTaskToken = token
        playbackMetadataTask = Task(priority: .utility) { @MainActor [weak self] in
            await self?.runPlaybackMetadataRead(
                identity: identity,
                token: token,
                service: service
            )
        }
    }

    private func inspectPlaybackMediaTracksIfNeeded() {
        guard isPlaying, !isLoading, let song = currentSong, song.embeddedMediaTracks == nil,
              !song.isStreamDescriptor, EmbeddedMediaTrackInventory.supports(song), let sourceManager,
              embeddedMediaInspection == nil else { return }
        let tagRead = playbackMetadataTask
        let task = Task(priority: .utility) { @MainActor [weak self] in
            await tagRead?.value
            guard let self, !Task.isCancelled,
                  let currentSong, EmbeddedMediaTrackInventory.sameMediaFile(song, currentSong) else { return }
            let stored = library?.storedSong(id: song.id)
            let known = stored.flatMap { EmbeddedMediaTrackInventory.sameMediaFile(song, $0) ? $0.embeddedMediaTracks : nil }
            let tracks: EmbeddedMediaTrackInventory?
            if let known { tracks = known }
            else { tracks = await sourceManager.embeddedTrackInventory(for: song) }
            guard var tracks, !Task.isCancelled, var playing = self.currentSong,
                  EmbeddedMediaTrackInventory.sameMediaFile(song, playing) else { return }
            if let library, var live = library.storedSong(id: song.id), EmbeddedMediaTrackInventory.sameMediaFile(song, live) {
                if let latest = live.embeddedMediaTracks { tracks = latest }
                else {
                    live.embeddedMediaTracks = tracks
                    library.replaceSong(live)
                }
            }
            if playing.embeddedMediaTracks != tracks {
                playing.embeddedMediaTracks = tracks
                self.currentSong = playing
                for index in queueEntries.indices where EmbeddedMediaTrackInventory.sameMediaFile(song, queueEntries[index].song) {
                    queueEntries[index].song.embeddedMediaTracks = tracks
                }
                updatePlaybackState()
            }
        }
        embeddedMediaInspection = (song, task)
    }

    private func runPlaybackMetadataRead(
        identity: PlaybackMetadataIdentity,
        token: UUID,
        service: MetadataBackfillService
    ) async {
        defer {
            if playbackMetadataTaskToken == token {
                playbackMetadataTask = nil
                playbackMetadataTaskIdentity = nil
                playbackMetadataTaskToken = nil
            }
        }

        while !Task.isCancelled {
            guard playbackMetadataTaskToken == token,
                  currentSong.map(PlaybackMetadataIdentity.init) == identity else {
                return
            }
            let result = await service.rereadTagsForPlayback(
                songID: identity.songID,
                expectedSourceID: identity.sourceID,
                awaitsCachedArtwork: currentSong?.fileFormat != .flac
            )
            guard !Task.isCancelled,
                  playbackMetadataTaskToken == token,
                  currentSong.map(PlaybackMetadataIdentity.init) == identity else {
                return
            }

            switch result {
            case .completed, .notNeeded:
                playbackMetadataFailureCounts[identity] = nil
                return
            case .alreadyReading, .unsupported, .cancelled:
                return
            case .failed:
                playbackMetadataFailureCounts[identity] =
                    PlaybackMetadataBackfillPolicy.maximumAttemptsPerPlayback
                return
            case .retryableFailure:
                guard PlaybackMetadataBackfillPolicy.shouldCountFailure(
                    isCancellation: false,
                    isTransient: true
                ) else {
                    return
                }
                let failureCount = (playbackMetadataFailureCounts[identity] ?? 0) + 1
                playbackMetadataFailureCounts[identity] = failureCount
                guard let delay = PlaybackMetadataBackfillPolicy.retryDelay(
                    afterFailedAttempt: failureCount
                ) else {
                    return
                }
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }
        }
    }

    /// 让出 audio session 给 Apple Music 系统播放器 — 停掉所有内部播放状态。
    ///
    /// 关键: 必须先 bump playID 让正在 in-flight 的 SFB `dataPlayedBack`
    /// completion handler 看到 guard 失败直接 return。否则我们调
    /// `stopPlayback()` 时, SFB lastBuffer 被认为 "完整播放完" → 触发
    /// `handleTrackEnd()` → 自动跳到队列下一首本地歌 → mini player 又切
    /// 回本地, 用户体感是"Apple Music 一闪而过又变回本地播放"。
    ///
    /// **不再清空 currentSong** ── mirror task 会从 appleMusic.nowPlayingSong
    /// 翻译过来设上, 让 NowPlayingView 复用同一份实现; 仅本地引擎和 time
    /// updater 停掉。
    private func yieldToAppleMusic(requestID: UUID) {
        let appleMusic = AppServices.shared.appleMusic
        guard appleMusic.isPlaybackStartAuthorized(requestID) else { return }
        registerPlayIntent()
        if isLiveRadio {
            stopRadioTransport(clearSelection: true)
        }
        playbackKind = .track
        appleMusicPlaybackTask?.cancel()
        appleMusicPlaybackTask = nil
        appleMusicTimeoutTask?.cancel()
        appleMusicTimeoutTask = nil
        activeAppleMusicRequestID = requestID
        // Use the Apple Music request itself as playID so every async callback,
        // mirror update and timeout has one shared generation identity.
        playID = requestID
        invalidateAutomaticAdvance(reason: "apple-music-handoff")
        decodingTask?.cancel(); decodingTask = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        stopTimeUpdater()
        currentTime = 0
        duration = 0
        isLoading = true
        isPlaying = false
        beginPlaybackErrorScope()
        isPrimuseManagingAppleMusicQueue = false
        startAppleMusicMirror(requestID: requestID)
        plog("⏸ yielded audio session to Apple Music (playID bumped)")
    }

    func applySpatialAudioSettings() {
        let settings = playbackSettings.snapshot()
        let effectsEnabled = settings.outputMode == .effects
        audioEngine.configureSpatialAudio(
            enabled: effectsEnabled && settings.spatialAudioEnabled,
            headTrackingEnabled: effectsEnabled && settings.spatialHeadTrackingEnabled
        )
    }

    func switchEmbeddedKaraokeAudio(_ file: EmbeddedKaraokeFile?, for song: Song) -> Bool {
        guard let currentSong, EmbeddedMediaTrackInventory.sameMediaFile(currentSong, song),
              !isCastingMode, !isAppleMusicMode, !isLiveRadio,
              activeStreamingDownloadPreparation == nil, file == nil || isKaraokeSessionActive else { return false }
        let position = interpolatedTime()
        let shouldPlay = isPlaying || (isLoading && interruptionResumePolicy.playbackIsIntended)
        pendingMusicVideoPlayID = nil
        stopMusicVideoPlayback(clearPlayer: true)
        embeddedKaraokeFile = file
        if file == nil, shouldPlay, usesVideoPipeline(for: song) {
            let id = UUID()
            playID = id
            beginAutomaticAdvanceTransport(itemID: song.id, reason: "karaoke-video-resume")
            stopTimeUpdater()
            audioEngine.stopPlayback()
            hasPreparedLocalPlayback = false
            decodingTask?.cancel()
            seekTask?.cancel()
            cancelGaplessTasks()
            cancelCrossfadeAttempt()
            isLoading = true
            currentTime = position
            Task { @MainActor [weak self] in
                guard let self, playID == id else { return }
                let result = await startMusicVideoPlaybackIfAvailable(for: song, playID: id, resumeTime: position)
                guard playID == id, result == .needsAudioFallback || result == .skipped else { return }
                seek(to: position, startPlaying: interruptionResumePolicy.playbackIsIntended, isRecovery: true)
            }
        } else {
            if file != nil { activeDecoderKind = .native }
            seek(to: position, startPlaying: shouldPlay, isRecovery: true)
        }
        return true
    }

    /// 卡拉OK舞台打开/关闭。打开时正在走系统播放器的歌切回 PCM 引擎。
    func setKaraokeSessionActive(_ active: Bool) {
        isKaraokeSessionActive = active
        if !active { embeddedKaraokeFile = nil }
        // 舞台上有自己的逐句循环,两套来回跳会打架。
        if active { clearABRepeat() }
        if active, isSystemAudioPlaybackActive, let id = playID {
            Task { @MainActor [weak self] in
                await self?.fallbackSystemAudioToPCM(playID: id, error: nil)
            }
            return
        }
        reconcileAirPlaySampleBufferBackend()
    }

    /// Request the source rate before selecting the graph's actual format.
    func applyOutputSampleRateMatching(for song: Song, expectedPlayID: UUID) async throws {
        guard (playbackSettings.matchOutputSampleRate || outputMode(for: song) == .highFidelity),
              let sr = song.sampleRate, sr > 0 else { return }
        try await prepareHardwareSampleRate(Double(sr), expectedPlayID: expectedPlayID)
    }

    private func prepareHardwareSampleRate(_ rate: Double, expectedPlayID: UUID) async throws {
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        _ = try await audioEngine.prepareHardwareSampleRate(rate)
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
    }

    /// Mac 独占输出时让设备的物理位深跟随这首歌；要在采样率协商之后、配图之前做。
    private func matchExclusiveOutputBitDepth(
        sourceBitDepth: Int?,
        carriesDSD: Bool,
        expectedPlayID: UUID
    ) async throws {
        #if os(macOS)
        guard let targetBitDepth = PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: sourceBitDepth,
            carriesDSD: carriesDSD
        ) else { return }
        await audioEngine.matchExclusiveOutputBitDepth(targetBitDepth)
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        #endif
    }

    private func beginOutputPipelineConfiguration(expectedPlayID: UUID) -> UUID {
        let token = UUID()
        outputPipelineConfiguration = (token, expectedPlayID)
        return token
    }

    private func endOutputPipelineConfiguration(_ token: UUID) {
        if outputPipelineConfiguration?.token == token {
            outputPipelineConfiguration = nil
        }
    }

    func shouldApplyReplayGain(_ settings: PlaybackSettings) -> Bool {
        settings.outputMode == .effects && settings.replayGainEnabled
    }

    func shouldUseCrossfade(_ settings: PlaybackSettings) -> Bool {
        // A medley is joined by crossfades whether or not they are on for
        // ordinary listening.
        settings.outputMode == .effects && (settings.crossfadeEnabled || isMedleyActive)
    }

    /// Builds a direct PCM graph only from the rate reported by the active
    /// route. A preferred source rate can be rejected (Bluetooth and HDMI are
    /// common examples); labelling the graph with that rejected value renders
    /// PCM at the wrong speed and pitch.
    private func safeDirectPCMFormat(
        requestedSourceSampleRate: Double?,
        outputMode: AudioOutputMode
    ) -> AVAudioFormat? {
        guard outputMode == .highFidelity else { return nil }
        let actualRate = audioEngine.currentHardwareSampleRate
        guard let resolvedRate = DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: requestedSourceSampleRate,
            actualHardwareSampleRate: actualRate
        ) else {
            plog("ℹ️ Direct PCM route rate is unavailable; using the output node's native format")
            return nil
        }
        if let requestedSourceSampleRate,
           !DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: requestedSourceSampleRate,
            actualHardwareSampleRate: actualRate
           ) {
            plog("ℹ️ Preferred PCM rate \(requestedSourceSampleRate) Hz unavailable; decoding safely at \(resolvedRate) Hz")
        }
        return audioEngine.directPCMFormat(sampleRate: resolvedRate)
    }

    /// Negotiates the render graph before decoder creation. DoP is only used
    /// when a DSP-free graph is selected and the output reports the exact DoP
    /// carrier sample rate. Unsupported routes safely fall back to PCM.
    func configureOutputPipeline(
        for song: Song,
        url: URL,
        expectedPlayID: UUID,
        forceDSDToPCM: Bool = false,
        reacquiringLocalRouteFocus: Bool = false
    ) async throws -> DSDPlaybackMode {
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        let configurationToken = beginOutputPipelineConfiguration(expectedPlayID: expectedPlayID)
        defer { endOutputPipelineConfiguration(configurationToken) }
        let settings = playbackSettings.snapshot()
        let graphMode = outputMode(for: song)
        let isLocalDSD = url.isFileURL && nativeDecoder.isDSD(url)
        try activateAudioSession(reacquiringLocalRouteFocus)
        // 把会话激活与后面的采样率协商分开计时:每首都重设会话值不值得省,看这一段(#170)。
        logPlayStage("session-activated", playID: expectedPlayID)
        #if os(macOS)
        audioEngine.prepareExclusiveOutput(
            requested: settings.exclusiveOutputEnabled,
            graphMode: graphMode
        )
        #endif
        // 打开 DSD 解码器要同步读文件头, 在 NAS / Files provider 上是真实
        // I/O。放到主线程外做, 回来后必须重新校验代次, 否则被顶掉的请求会
        // 继续去配置引擎。
        let probe = DSDOutputProbePolicy.required(
            isLocalDSD: isLocalDSD,
            outputModeIsHighFidelity: graphMode == .highFidelity,
            dsdPlaybackModeIsPCM: forceDSDToPCM || settings.dsdPlaybackMode == .pcm
        )

        var dopFormat: AVAudioFormat?
        if probe == .dopThenPCM {
            dopFormat = try? await nativeDecoder.dsdOutputFormatOffMain(for: url, mode: .dop)
            // 探测是否拿到格式都已经挂起过, 被顶掉的请求不能继续往下配置。
            guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
        }
        if let dopFormat {
            try await prepareHardwareSampleRate(dopFormat.sampleRate, expectedPlayID: expectedPlayID)
            try await matchExclusiveOutputBitDepth(
                sourceBitDepth: nil,
                carriesDSD: true,
                expectedPlayID: expectedPlayID
            )
            if audioEngine.hardwareSupportsDoPCarrier(dopFormat),
               try audioEngine.prepareDSDCarrier(dopFormat) {
                plog("🎧 DSD output: DoP \(dopFormat.sampleRate) Hz direct")
                return .dop
            }
            plog("ℹ️ DoP carrier \(dopFormat.sampleRate) Hz unavailable; falling back to PCM")
        }

        var directPCMFormat: AVAudioFormat?
        var dsdPCMFormat: AVAudioFormat?
        if probe != .none {
            dsdPCMFormat = try? await nativeDecoder.dsdOutputFormatOffMain(for: url, mode: .pcm)
            guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
        }
        if let pcmFormat = dsdPCMFormat {
            try await prepareHardwareSampleRate(pcmFormat.sampleRate, expectedPlayID: expectedPlayID)
            try await matchExclusiveOutputBitDepth(
                sourceBitDepth: nil,
                carriesDSD: true,
                expectedPlayID: expectedPlayID
            )
            directPCMFormat = safeDirectPCMFormat(
                requestedSourceSampleRate: pcmFormat.sampleRate,
                outputMode: graphMode
            )
        } else {
            // 离线精简副本按 44.1 / 48 kHz 编码, 资料库里记的是原文件的采样率。
            var sourceSampleRate = OfflineCompactArtifact.isCompactURL(url)
                ? nil
                : song.sampleRate.map(Double.init)
            if sourceSampleRate == nil, url.isFileURL {
                let decoder: any PrimuseAudioDecoder = await usesFFmpegDecoder(
                    for: song,
                    url: url
                ) ? ffmpegDecoder : nativeDecoder
                sourceSampleRate = try? await decoder.fileInfo(for: url).sampleRate
                guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
            }
            if (settings.matchOutputSampleRate || graphMode == .highFidelity),
               let sourceSampleRate,
               sourceSampleRate > 0 {
                try await prepareHardwareSampleRate(sourceSampleRate, expectedPlayID: expectedPlayID)
            }
            if graphMode == .highFidelity {
                // 离线精简副本是 AAC，资料库里记的位深属于原文件。
                try await matchExclusiveOutputBitDepth(
                    sourceBitDepth: OfflineCompactArtifact.isCompactURL(url) ? nil : song.bitDepth,
                    carriesDSD: song.audioQuality == .dsd,
                    expectedPlayID: expectedPlayID
                )
            }
            directPCMFormat = safeDirectPCMFormat(
                requestedSourceSampleRate: sourceSampleRate,
                outputMode: graphMode
            )
        }

        try audioEngine.configure(
            outputMode: graphMode,
            directSourceFormat: directPCMFormat,
            preferAirPlaySampleBuffer: shouldUseAirPlaySampleBufferBackend(for: song)
        )
        return .pcm
    }

    private func observeSpatialAudioSettings() {
        withObservationTracking {
            _ = playbackSettings.spatialAudioEnabled
            _ = playbackSettings.spatialHeadTrackingEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applySpatialAudioSettings()
                self.observeSpatialAudioSettings()
            }
        }
    }

    /// 抽歌偏好(#332)换了: 随机开着、顺序归 Primuse 管时, 这一轮按新偏好重排, 和打开随机时
    /// 一样当前这首留在原地。Apple Music 自己排随机顺序时不动, 设置里写明了不生效。
    /// 不是完全随机时先把年归档里的次数读进来, 第一次排就按全部记录算。
    private func observeShufflePreference() {
        let observed = playbackSettings.shufflePreference
        if observed != .uniform {
            ShufflePlayCountStore.shared.loadArchivedCountsIfNeeded()
        }
        withObservationTracking {
            _ = playbackSettings.shufflePreference
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeShufflePreference()
                // iCloud 推来别的播放设置时整包字段都会重新赋值一遍; 偏好其实没变就不重排。
                let preference = self.playbackSettings.shufflePreference
                guard preference != observed else { return }
                if preference != .uniform {
                    await ShufflePlayCountStore.shared.loadArchivedCountsIfNeeded()?.value
                }
                guard self.usesManagedShuffleOrder, !self.queueEntries.isEmpty else { return }
                self.cancelPreparedQueueSuccessor()
                self.rebuildShuffleOrder()
                self.prefetchNextSong()
                self.persistPlaybackSession()
            }
        }
    }

    /// A cold restore selects a song without preparing audio. Its settings are
    /// applied when playback starts, without activating the session early.
    var canRebuildOutputPipelineForSettingsChange: Bool {
        currentSong != nil && (isPlaying || hasPreparedLocalPlayback) && !isLoading && !isSystemMediaPlaybackActive
    }

    /// Output-mode and DSD-policy changes alter the graph itself. Rebuild at
    /// the current playback position so the selection takes effect immediately
    /// without waiting for the next track.
    private func observeOutputPipelineSettings() {
        withObservationTracking {
            _ = playbackSettings.outputMode
            _ = playbackSettings.dsdPlaybackMode
            #if os(macOS)
            _ = playbackSettings.exclusiveOutputEnabled
            #endif
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if os(macOS)
                self.audioEngine.exclusiveOutputRequested = self.playbackSettings.exclusiveOutputEnabled
                #endif
                self.equalizerService.setCalibrationOutputMode(self.playbackSettings.outputMode)
                if self.canRebuildOutputPipelineForSettingsChange {
                    self.seek(to: self.currentTime, startPlaying: self.isPlaying)
                } else {
                    self.applySpatialAudioSettings()
                    self.applyPlaybackRate()
                }
                self.observeOutputPipelineSettings()
            }
        }
    }

    private func setupAudioSessionCallbacks() {
        let manager = AudioSessionManager.shared

        manager.onExclusivePlaybackRestored = { [weak self] in
            self?.updateNowPlayingInfo()
        }

        #if os(iOS)
        manager.onPlaybackSessionActivated = { [weak self] in
            self?.resampleCarAudioRoute(reason: "session-activated")
        }
        manager.onLastPhoneCallEnded = { [weak self] in
            self?.scheduleInterruptionResumeCheck(after: .phoneCallEnded)
        }
        #endif

        manager.onInterruptionBegan = { [weak self] interruptionTime in
            guard let self else { return }
            self.transportDisturbanceGeneration &+= 1
            self.cancelAppActivationInterruptionRecovery()
            self.clearBluetoothHFPDeferredResume()
            self.authorizedResumeVerificationTask?.cancel()
            let hadPendingMusicVideo = self.pendingMusicVideoPlayID != nil
            self.pendingMusicVideoPlayID = nil
            if hadPendingMusicVideo {
                self.sourceManager?.cancelMusicVideoDownloads(keeping: nil)
            }
            let hadPendingRadioResolution = self.pendingRadioResolutionID != nil
            self.pendingRadioResolutionID = nil
            let configurationRecoveryWasActive = self.hasConfigurationRecoveryActivityEvidence
            let musicVideoSeekWasActive = self.hasMusicVideoSeekActivityEvidence
            let appleMusic = AppServices.shared.appleMusic
            let hasAppleMusicRequest = self.isAppleMusicMode
                || self.activeAppleMusicRequestID != nil
                || appleMusic.activePlaybackRequestID != nil
            guard self.currentSong != nil
                    || hasAppleMusicRequest
                    || hadPendingRadioResolution else { return }
            // A configuration notification can precede the interruption. Cancel
            // its speculative recovery before reading/publishing any paused state;
            // only the interruption lifecycle may authorize a resume now.
            self.cancelPendingConfigurationRecovery()
            let pendingAppleMusicRequestID = self.activeAppleMusicRequestID
                ?? appleMusic.activePlaybackRequestID
            let appleMusicRequestIsPending = pendingAppleMusicRequestID.map {
                appleMusic.playbackPhase(for: $0) == .pending
            } ?? false
            let appleMusicStartIsInFlight = pendingAppleMusicRequestID.map {
                appleMusic.isSystemStartInFlight($0)
            } ?? false
            if AppleMusicAudioSessionInterruptionPolicy.shouldDeferToSystemTransport(
                hasActivePlaybackRequest: hasAppleMusicRequest,
                requestIsPending: appleMusicRequestIsPending,
                systemStartIsInFlight: appleMusicStartIsInFlight
            ) {
                // ApplicationMusicPlayer takes over the route after Primuse's
                // local engine yields. That handoff interrupts our dormant
                // AVAudioSession, often before MusicKit has confirmed the
                // start. Keep MusicKit authoritative so the handoff cannot
                // clear queue intent or strand a mixed-source queue in a
                // paused state. Genuine calls/route interruptions are mirrored
                // by MusicKit; its end watchdog remains suppressed until its
                // clock advances.
                if appleMusicRequestIsPending {
                    appleMusic.markStartInterrupted()
                    plog("Apple Music start interruption left to MusicKit")
                } else {
                    appleMusic.markPlaybackInterrupted()
                    plog("🔇 Active Apple Music interruption delegated to MusicKit")
                }
                return
            }
            if appleMusicRequestIsPending, let pendingAppleMusicRequestID {
                // This request never produced audio. In particular, currentSong
                // may still describe the previous local item while an ownership
                // handoff is awaiting a renderer. Cancel the pending generation
                // instead of minting a resume ticket for that stale visible item.
                self.appleMusicPlaybackTask?.cancel()
                self.appleMusicPlaybackTask = nil
                self.appleMusicTimeoutTask?.cancel()
                self.appleMusicTimeoutTask = nil
                appleMusic.cancelPlaybackRequest(pendingAppleMusicRequestID)
                if self.activeAppleMusicRequestID == pendingAppleMusicRequestID {
                    self.activeAppleMusicRequestID = nil
                }
                self.invalidateAutomaticAdvance(reason: "interruption-pending-apple-music")
                self.stopTimeUpdater()
                self.audioEngine.suspendPlaybackClockReads()
                self.isLoading = false
                self.isPlaying = false
                self.updateNowPlayingInfo()
                self.updatePlaybackState()
                return
            }
            // A cold catalog request may not have mirrored currentSong yet.
            // It was never actually playing, so the interruption only cancels
            // its pending start; it must not create an automatic resume ticket.
            guard self.currentSong != nil else {
                self.isLoading = false
                self.isPlaying = false
                self.stopTimeUpdater()
                self.updateNowPlayingInfo()
                self.updatePlaybackState()
                return
            }
            // Casting owns playback on another device and is not interrupted by
            // this phone's AVAudioSession. Its polling remains authoritative.
            guard !self.isCastingMode else { return }
            // The engine may already be stopped by the time AVAudioSession
            // delivers `.began`. Use the last state that was published after
            // validating the real backend output, never the raw mirrored flag.
            let wasPlaying = self.lastPublishedPlaybackWasActive
                || configurationRecoveryWasActive
                || musicVideoSeekWasActive
                || self.isRemotePlaybackBuffering
            let wasAwaitingInterruptionEnd = self.interruptionResumePolicy
                .isAwaitingInterruptionEnd
            self.interruptionResumePolicy.interruptionBegan(
                wasActuallyPlaying: wasPlaying && !manager.isHandlingRouteDisconnectInterruption,
                currentItemID: self.currentSong?.id,
                requiresWirelessOutput: Self.interruptionOutput != .other
            )
            self.configurationRecoveryActivityEvidence = nil
            self.musicVideoSeekActivityEvidence = nil
            let preservedExistingTicket = wasAwaitingInterruptionEnd
                && !wasPlaying
                && self.interruptionResumePolicy.isAwaitingInterruptionEnd
            let frozenProgress = self.interpolatedTime(at: interruptionTime)
            // The interruption now owns recovery; a Range refill cannot resume
            // the old node or suppress the authorized same-position rebuild.
            self.remotePlaybackBufferingStartedAt = nil
            self.stopTimeUpdater()
            self.audioEngine.suspendPlaybackClockReads()
            if self.isSystemMediaPlaybackActive {
                self.activeSystemMediaPlayer?.pause()
                self.removeMusicVideoObservers()
            }
            self.invalidateAutomaticAdvance(reason: "interruption-began")
            // Once a fade has committed, currentSong already points at the
            // incoming track while the engine's primary node still belongs to
            // the outgoing one. The cached visible clock already belongs to the
            // incoming song, so finish the node swap without querying a graph
            // that AVFAudio may have stopped before delivering this callback.
            self.cancelCrossfadeAttempt(
                finishingCommittedTransition: true,
                completionMode: .preserveCachedProgress
            )
            if !preservedExistingTicket {
                self.currentTime = frozenProgress
                self.pendingRecoveryTime = frozenProgress
            }
            self.needsPlaybackRecovery = self.needsPlaybackRecovery || wasPlaying
            if self.isLiveRadio {
                // A delayed reconnect is an internal recovery attempt, not a
                // user Play. Quiesce every radio backend and give authorized
                // interruption end a fresh playID to rebuild the same station.
                self.playID = UUID()
                self.radioReconnectTask?.cancel()
                self.radioReconnectTask = nil
                self.radioPlaybackController.stop()
                self.radioLiveStreamSource?.cancel()
                self.radioLiveStreamSource = nil
                self.decodingTask?.cancel()
                self.decodingTask = nil
                self.audioEngine.stopPlayback()
                self.hasPreparedLocalPlayback = false
                self.isLoading = false
            }
            if !self.isAppleMusicMode, !self.isLiveRadio {
                // An in-flight local/MV rebuild must not swallow the one-shot
                // authorized interruption end behind the generic isLoading
                // resume guard. Its stale task is already disqualified above.
                self.isLoading = false
            }

            if preservedExistingTicket {
                self.scheduleAppActivationInterruptionRecovery()
            }

            // Sync UI to paused state — the engine was already stopped by the system.
            self.isPlaying = false
            self.updateNowPlayingInfo()
            self.updatePlaybackState()
        }

        manager.onInterruptionEnded = { [weak self] systemShouldResume in
            guard let self else { return }
            self.cancelAppActivationInterruptionRecovery()
            let appleMusic = AppServices.shared.appleMusic
            if self.isAppleMusicMode
                || self.activeAppleMusicRequestID != nil
                || appleMusic.activePlaybackRequestID != nil {
                appleMusic.markInterruptionEnded()
            }
            if systemShouldResume && manager.hasActivePhoneCall {
                return // A second call may still own the session.
            }
            let requiresWirelessOutput = self.interruptionResumePolicy.pendingInterruptionRequiresWirelessOutput
            let resumedProvisionally = self.interruptionResumePolicy.hasProvisionalResume(for: self.currentSong?.id)
            let shouldResume = self.interruptionResumePolicy.interruptionEnded(
                systemShouldResume: systemShouldResume,
                currentItemID: self.currentSong?.id
            )
            guard shouldResume else {
                if !systemShouldResume && (resumedProvisionally || self.bluetoothHFPSuspendedSongID != nil) {
                    self.pause()
                }
                self.updateNowPlayingInfo()
                self.updatePlaybackState()
                return
            }
            self.resumeAfterAuthorizedInterruption(source: "system-ended", requiresWirelessOutput: requiresWirelessOutput)
        }

        manager.onConfigurationChange = { [weak self] configurationChangeTime, engineGraph in
            guard let self, self.currentSong != nil else { return }
            self.transportDisturbanceGeneration &+= 1
            #if os(macOS)
            guard self.audioEngine.ownsConfigurationChange(from: engineGraph) else { return }
            if let configuration = self.outputPipelineConfiguration,
               configuration.playID == self.playID {
                // The in-flight configuration will rebuild using the settled
                // hardware format. A parallel seek would cancel that work and
                // repeat the same rate request.
                self.audioEngine.markHardwareConfigurationChanged()
                plog("🔧 Hardware change handled by the active output configuration")
                return
            }
            #endif
            let appleMusic = AppServices.shared.appleMusic
            // MusicKit, radio, casting, and AVPlayer own their route recovery.
            // Restarting the dormant local engine here would overwrite their
            // visible playing state after an otherwise successful route change.
            guard !self.isAppleMusicMode,
                  self.activeAppleMusicRequestID == nil,
                  appleMusic.activePlaybackRequestID == nil,
                  !self.isLiveRadio,
                  !self.isCastingMode,
                  (self.pendingMusicVideoPlayID == nil
                    || self.pendingMusicVideoPlayID != self.playID),
                  !self.isSystemMediaPlaybackActive else { return }
            if self.localRouteFocusRecoveryOwnerPlayID == self.playID {
                if AudioSessionManager.shared.outputRouteIsBuiltIn {
                    plog("🔧 Audio engine configuration change absorbed by local route focus recovery")
                    return
                }
                // The route changed again before recovery completed. Let the
                // ordinary configuration pipeline rebuild for the new output.
                self.localRouteFocusRecoveryOwnerPlayID = nil
            }
            // The graph rebuild below can itself enqueue a configuration
            // notification. Suppress only that explicitly-owned rebuild,
            // never every notification that happens to arrive while loading.
            #if !os(macOS)
            if self.configurationRecoveryOwnerPlayID == self.playID {
                // Consume exactly one notification emitted by our own graph
                // rebuild. A second notification may be a real route/config
                // change and must invalidate the replacement pipeline.
                self.configurationRecoveryOwnerPlayID = nil
                plog("🔧 Audio engine configuration change absorbed by active configuration recovery")
                return
            }
            #endif
            // Putting headphones back on often changes the output while the
            // resume is still waiting for the network. Restarting the rebuild
            // here would cancel that fetch and begin the wait again; let it
            // finish and rebuild for the new output once its audio is on disk.
            if let waiting = self.seekAwaitingFirstBufferPlayID,
               waiting == self.playID,
               self.isLoading,
               !AudioSessionManager.shared.outputRouteIsBluetoothHFP {
                self.audioEngine.markHardwareConfigurationChanged()
                self.seekOutputRebuildPendingPlayID = waiting
                plog("🔧 Hardware change while the rebuild waits for its first buffer; output is rebuilt once it arrives")
                return
            }
            self.audioEngine.markHardwareConfigurationChanged()
            let carriedConfigurationActivity = self.hasConfigurationRecoveryActivityEvidence
            let shouldAutoResume = (
                self.isPlaying || self.isLoading || carriedConfigurationActivity
            )
                && self.interruptionResumePolicy.playbackIsIntended
            let interruptedActivityWasPublished = self.lastPublishedPlaybackWasActive
                || carriedConfigurationActivity
                || self.isRemotePlaybackBuffering
            let frozenProgress = self.interpolatedTime(at: configurationChangeTime)
            self.remotePlaybackBufferingStartedAt = nil
            self.stopTimeUpdater()
            self.audioEngine.suspendPlaybackClockReads()
            self.invalidateAutomaticAdvance(reason: "engine-configuration-change")
            self.cancelCrossfadeAttempt(
                finishingCommittedTransition: true,
                completionMode: .preserveCachedProgress
            )
            self.currentTime = frozenProgress
            self.pendingRecoveryTime = frozenProgress
            self.needsPlaybackRecovery = self.hasPreparedLocalPlayback
                || self.needsPlaybackRecovery
                || shouldAutoResume
            self.isPlaying = false
            self.updateNowPlayingInfo()
            self.updatePlaybackState()

            guard shouldAutoResume, let songID = self.currentSong?.id else {
                self.configurationRecoveryActivityEvidence = nil
                return
            }
            if interruptedActivityWasPublished {
                self.configurationRecoveryActivityEvidence = .init(
                    itemID: songID,
                    rebuildPlayID: nil
                )
            } else {
                self.configurationRecoveryActivityEvidence = nil
            }
            // Configuration and interruption notifications use different queues;
            // Apple does not guarantee their order. Do not reactivate the
            // nonmixable playback session from this callback. Preserve the last
            // published active snapshot for a possible interruption-began ticket,
            // then allow a short settle window. A real interruption cancels this
            // candidate and becomes the sole resume authority.
            self.lastPublishedPlaybackWasActive = interruptedActivityWasPublished
            self.scheduleConfigurationRecovery(for: songID)
        }
    }

    private func scheduleConfigurationRecovery(for songID: String, attempt: Int = 0) {
        configurationRecoveryTask?.cancel()
        configurationRecoveryPendingSongID = songID
        configurationRecoveryTask = Task { @MainActor [weak self] in
            do {
                // Give interruptionNotification (main queue) or a route-loss
                // notification time to overtake the engine's internal callback.
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self,
                  self.configurationRecoveryPendingSongID == songID else { return }
            self.configurationRecoveryTask = nil
            if self.attemptPendingConfigurationRecovery() { return }
            // Still blocked (typically HFP is not released yet). A route change
            // normally wakes this candidate, but iOS does not guarantee one, so
            // re-arm a bounded number of times instead of hanging forever.
            guard self.configurationRecoveryPendingSongID == songID,
                  attempt < 8 else {
                self.cancelPendingConfigurationRecovery()
                self.configurationRecoveryActivityEvidence = nil
                return
            }
            self.scheduleConfigurationRecovery(for: songID, attempt: attempt + 1)
        }
    }

    @discardableResult
    private func attemptPendingConfigurationRecovery() -> Bool {
        guard let songID = configurationRecoveryPendingSongID else { return false }
        guard interruptionResumePolicy.playbackIsIntended,
              currentSong?.id == songID else {
            cancelPendingConfigurationRecovery()
            configurationRecoveryActivityEvidence = nil
            return false
        }
        guard !interruptionResumePolicy.isAwaitingInterruptionEnd,
              bluetoothHFPSuspendedSongID == nil,
              !AudioSessionManager.shared.hasActivePhoneCall,
              !isPlaybackActuallyActive,
              !AudioSessionManager.shared.outputRouteIsBluetoothHFP else {
            return false
        }
        cancelPendingConfigurationRecovery()
        seek(
            to: pendingRecoveryTime,
            startPlaying: true,
            isRecovery: true,
            isConfigurationRecovery: true
        )
        return true
    }

    #if os(iOS)
    /// 「与其他 App 同时播放」: 会话类别跟着设置走, CarPlay 连着时由会话管理自己退回不混音。
    private func applyAudioSessionMixing() {
        AudioSessionManager.shared.setMixingPreference(
            requested: playbackSettings.mixesWithOtherAudio,
            carPlayActive: isCarPlaySceneActive
        )
    }

    private func observeAudioSessionMixingSetting() {
        withObservationTracking {
            _ = playbackSettings.mixesWithOtherAudio
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyAudioSessionMixing()
                self.observeAudioSessionMixingSetting()
            }
        }
    }

    /// 播放页的音量条此刻调不调应用内音量(#463)。Apple Music 歌曲由系统播放器出声、投放时声音在
    /// 远端设备上, 这一级增益都管不到, 那时仍是系统音量条。
    var showsApplicationVolume: Bool {
        audioEngine.applicationVolumeEnabled && !isAppleMusicMode && !isCastingMode
    }

    /// 「应用内音量」开着、且是音效输出时才加这一级增益; 高保真直通图里没有混音器。
    /// 开关一变, 电台、MV 这些各自的播放器也跟着换到同一个音量。
    private func applyApplicationVolumeSetting() {
        let enabled = playbackSettings.applicationVolumeEnabled && playbackSettings.outputMode == .effects
        guard let volume = audioEngine.setApplicationVolumeEnabled(enabled) else { return }
        radioPlaybackController.setVolume(volume)
        activeSystemMediaPlayer?.volume = volume
    }

    private func observeApplicationVolumeSetting() {
        withObservationTracking {
            _ = playbackSettings.applicationVolumeEnabled
            _ = playbackSettings.outputMode
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyApplicationVolumeSetting()
                self.observeApplicationVolumeSetting()
            }
        }
    }

    private func observeCarAudioRouteState() {
        guard carPlayConnectObserver == nil else { return }
        // A restored player may publish metadata before didConnect reaches its
        // observer. Give CarPlay a stable title in that first snapshot as well.
        isCarPlaySceneActive = UIApplication.shared.connectedScenes.contains {
            $0 is CPTemplateApplicationScene && $0.activationState != .unattached
        }
        // currentRoute performs synchronous IPC; lyric ticks only need the
        // latest route snapshot, which route-change notifications, session
        // activation and foregrounding keep current.
        isCarAudioRouteConnected = Self.isCarAudioRouteActive()
        plog("🚗 car state at launch scene=\(isCarPlaySceneActive) carAudio=\(isCarAudioRouteConnected) outputs=[\(Self.currentOutputPortTypes())]")
        refreshAudioSessionOutputDelay()
        let center = NotificationCenter.default

        carPlayConnectObserver = center.addObserver(
            forName: .primuseCarPlaySceneDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCarPlaySceneActive = true
                self.refreshAudioSessionOutputDelay()
                self.applyAudioSessionMixing()
                self.refreshSystemLyricsPresentation()
                self.forceAudioOnlyIfNeeded()
            }
        }

        carPlayDisconnectObserver = center.addObserver(
            forName: .primuseCarPlaySceneDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCarPlaySceneActive = false
                self.applyAudioSessionMixing()
                self.refreshSystemLyricsPresentation()
            }
        }

        carAudioRouteObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // userInfo 不是 Sendable, 在 hop 出去之前先取出原始值和旧路由
            // 的 Sendable port-type 快照。当前路由在主 actor 上现取, 避免把
            // AVAudioSessionRouteDescription 捕获进 Task。
            let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let previousOutputs = (
                note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                    as? AVAudioSessionRouteDescription
            )?.outputs ?? []
            let previousRouteWasAirPlay = previousOutputs.contains { $0.portType == .airPlay }
            let previousRouteWasWireless = previousOutputs.contains { Self.isBluetoothOrCarOutput($0.portType) }
            let previousRouteHadExternalOutput = previousOutputs.contains {
                $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
            }
            let currentOutputs = AVAudioSession.sharedInstance().currentRoute.outputs
            let previousOutputTypes = previousOutputs.map { $0.portType.rawValue }.joined(separator: ",")
            let currentOutputTypes = currentOutputs.map { $0.portType.rawValue }.joined(separator: ",")
            let previousOutputUIDs = Set(previousOutputs.map(\.uid).filter { !$0.isEmpty })
            let hasSameOutputDevice = currentOutputs.contains { previousOutputUIDs.contains($0.uid) }
            let routeChangeTime = Date()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                let session = AVAudioSession.sharedInstance()
                let handlingOutputs = session.currentRoute.outputs
                let wasCarAudioConnected = self.isCarAudioRouteConnected
                self.isCarAudioRouteConnected = handlingOutputs.contains { $0.portType == .carAudio }
                self.refreshAudioSessionOutputDelay()
                if wasCarAudioConnected != self.isCarAudioRouteConnected {
                    plog("🚗 car audio route changed carAudio=\(self.isCarAudioRouteConnected) scene=\(self.isCarPlaySceneActive)")
                    self.refreshSystemLyricsPresentation()
                }
                let handlingOutputTypes = handlingOutputs
                    .map { $0.portType.rawValue }
                    .joined(separator: ",")
                let handlingRouteHasExternalOutput = handlingOutputs.contains {
                    $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver
                }
                let handlingRouteIsBuiltIn = handlingOutputs.contains {
                    $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver
                }
                plog("🔀 Audio route changed reason=\(String(describing: reason)) raw=\(reasonValue.map(String.init) ?? "nil") previous=[\(previousOutputTypes)] observed=[\(currentOutputTypes)] handling=[\(handlingOutputTypes)] sameOutputDevice=\(hasSameOutputDevice) song=\(self.currentSong?.id ?? "nil") time=\(String(format: "%.3f", self.currentTime)) playing=\(self.isPlaying) loading=\(self.isLoading) intended=\(self.interruptionResumePolicy.playbackIsIntended) awaitingInterruptionEnd=\(self.interruptionResumePolicy.isAwaitingInterruptionEnd) otherAudio=\(session.isOtherAudioPlaying)")
                let reasonIsOldDeviceUnavailable = reason == .oldDeviceUnavailable
                if self.recoverLocalAudioFocusAfterAirPlayReturn(
                    previousRouteWasAirPlay: previousRouteWasAirPlay,
                    currentRouteIsBuiltIn: handlingRouteIsBuiltIn,
                    reasonIsOldDeviceUnavailable: reasonIsOldDeviceUnavailable,
                    at: routeChangeTime
                ) {
                    self.forceAudioOnlyIfNeeded()
                    return
                }
                if AudioOutputRouteLossPolicy.shouldPause(
                    reasonIsOldDeviceUnavailable: reasonIsOldDeviceUnavailable,
                    previousRouteHadExternalOutput: previousRouteHadExternalOutput,
                    currentRouteHasExternalOutput: handlingRouteHasExternalOutput
                ) {
                    if previousRouteWasWireless && self.preserveInterruptedWirelessPlaybackOnRouteLoss() {
                        // The interruption has already silenced the player. The
                        // receiver can briefly replace the headset during a call.
                        plog("Audio interruption waiting for Bluetooth or car output")
                        return
                    }
                    self.handleOutputDeviceDisappeared()
                    return
                }
                // HFP → A2DP 的切回不保证再发一次引擎配置变更(挂起时引擎
                // 已停), route change 同时唤醒“已获系统授权”和“纯配置
                // 变化”两类候选; 前者优先, 且二者互不冒充恢复授权。
                if !self.attemptBluetoothHFPDeferredResume() {
                    self.attemptPendingConfigurationRecovery()
                }
                self.forceAudioOnlyIfNeeded()
                self.reconcileAirPlaySampleBufferBackendForRouteChange()
            }
        }
    }

    /// An active long-form session stays active while its output moves from
    /// AirPlay back to the phone. Because activation did not change, iOS does
    /// not run non-mixable focus arbitration again and another app that was
    /// using the built-in output can remain audible. Rebuild the local graph
    /// at the same position and explicitly reacquire the session once the
    /// complete engine has stopped.
    @discardableResult
    private func recoverLocalAudioFocusAfterAirPlayReturn(
        previousRouteWasAirPlay: Bool,
        currentRouteIsBuiltIn: Bool,
        reasonIsOldDeviceUnavailable: Bool,
        at routeChangeTime: Date
    ) -> Bool {
        guard let song = currentSong else { return false }
        let appleMusic = AppServices.shared.appleMusic
        let supportsLocalPipelineRecovery = !isAppleMusicMode
            && activeAppleMusicRequestID == nil
            && appleMusic.activePlaybackRequestID == nil
            && !isLiveRadio
            && !isCastingMode
            && (pendingMusicVideoPlayID == nil || pendingMusicVideoPlayID != playID)
            && !isSystemMediaPlaybackActive
        let playbackWasActive = isPlaybackActuallyActive
            || lastPublishedPlaybackWasActive
            || hasConfigurationRecoveryActivityEvidence

        guard AirPlayReturnFocusRecoveryPolicy.shouldReacquire(
            previousRouteWasAirPlay: previousRouteWasAirPlay,
            currentRouteIsBuiltIn: currentRouteIsBuiltIn,
            reasonIsOldDeviceUnavailable: reasonIsOldDeviceUnavailable,
            playbackWasActive: playbackWasActive,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended,
            isAwaitingInterruptionEnd: interruptionResumePolicy.isAwaitingInterruptionEnd,
            supportsLocalPipelineRecovery: supportsLocalPipelineRecovery
        ) else { return false }

        let frozenProgress = configurationRecoveryPendingSongID == song.id
            ? pendingRecoveryTime
            : interpolatedTime(at: routeChangeTime)
        cancelPendingConfigurationRecovery()
        configurationRecoveryActivityEvidence = .init(
            itemID: song.id,
            rebuildPlayID: nil
        )
        pendingRecoveryTime = frozenProgress
        needsPlaybackRecovery = true
        plog("📱 AirPlay returned to built-in output — reacquiring local playback focus")
        seek(
            to: frozenProgress,
            startPlaying: true,
            isRecovery: true,
            isConfigurationRecovery: true,
            reacquiringLocalRouteFocus: true
        )
        return true
    }

    /// 输出设备消失 —— 车机熄火 / 拔耳机 / 蓝牙断开都归这一类。
    ///
    /// 系统此时会把路由切到内置扬声器并继续播放, 于是音乐突然从手机公放出来。
    /// Apple 对这个 reason 的既定做法就是暂停: 用户拔掉设备的动作本身就表示
    /// "我不想再听了", 而不是"请换个喇叭接着放"。
    ///
    /// 用 `pause()` 而不是 `stop()` —— 保留曲目和进度, 重新插上耳机 / 上车后
    /// 用户按播放就能接着听。
    private func handleOutputDeviceDisappeared() {
        // A cold radio request has not installed currentSong yet. Cancel its
        // resolver before any early return so it cannot start on the phone
        // speaker after the selected output disappears.
        pendingRadioResolutionID = nil
        cancelPendingConfigurationRecovery()
        clearBluetoothHFPDeferredResume()
        // A local AVAudioSession route change does not describe the renderer
        // that owns a cast session, so it must not pause remote playback.
        guard !isCastingMode else {
            plog("🔌 Local output disappeared while casting — remote transport unchanged")
            return
        }
        let appleMusic = AppServices.shared.appleMusic
        let hasAppleMusicRequest = activeAppleMusicRequestID != nil
            || appleMusic.activePlaybackRequestID != nil
        guard currentSong != nil || hasAppleMusicRequest,
              hasAppleMusicRequest
                || isPlaying
                || isLoading
                || interruptionResumePolicy.playbackIsIntended else { return }
        plog("🔌 Output device disappeared (CarPlay/headphones/BT) — pausing instead of falling back to the speaker")
        pause()
    }

    private func forceAudioOnlyIfNeeded() {
        guard shouldForceAudioOnly,
              isMusicVideoPlaybackActive,
              isPlaying || isLoading else { return }
        Task { await replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: true) }
    }
    #endif

    func clearPendingPlaybackRecovery() {
        needsPlaybackRecovery = false
        pendingRecoveryTime = 0
        pendingRecoveryIsColdSessionRestore = false
        clearBluetoothHFPDeferredResume()
    }

    private enum InterruptionOutput {
        case wirelessMusic, handsFree, other
    }

    #if os(iOS)
    private nonisolated static func isBluetoothOrCarOutput(_ port: AVAudioSession.Port) -> Bool {
        port == .carAudio || port == .bluetoothA2DP || port == .bluetoothLE || port == .bluetoothHFP
    }
    #endif

    private static var interruptionOutput: InterruptionOutput {
        #if os(iOS)
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outputs.contains(where: { $0.portType == .bluetoothHFP }) { return .handsFree }
        if outputs.contains(where: { isBluetoothOrCarOutput($0.portType) }) { return .wirelessMusic }
        #endif
        return .other
    }

    private func preserveInterruptedWirelessPlaybackOnRouteLoss() -> Bool {
        if interruptionResumePolicy.preserveInterruptionOnWirelessRouteLoss(currentItemID: currentSong?.id) {
            return true
        }
        guard bluetoothHFPSuspendedSongID != nil else { return false }
        if bluetoothHFPResumeWatchdogTask == nil { scheduleBluetoothHFPResumeWatchdog() }
        return true
    }

    private func resumeAfterAuthorizedInterruption(source: String, requiresWirelessOutput: Bool) {
        guard !isPlaybackActuallyActive, currentSong != nil else {
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        // The interruption may end before the recording app releases HFP.
        // Reactivating our nonmixable playback session here would interrupt
        // that app again. Keep the one-shot resume bound to this item until a
        // later route change confirms that Bluetooth is back on A2DP.
        let output = Self.interruptionOutput
        if output == .handsFree || (requiresWirelessOutput && output != .wirelessMusic) {
            bluetoothHFPSuspendedSongID = currentSong?.id
            scheduleBluetoothHFPResumeWatchdog()
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        plog("🔊 Resuming authorized interruption source=\(source)")
        resumeCurrentPlayback(registeringUserIntent: false)
        scheduleAuthorizedResumeVerification(requiresWirelessOutput: requiresWirelessOutput)
    }

    @discardableResult
    private func attemptInterruptionResume(after release: InterruptionRelease) -> Bool {
        let requiresWirelessOutput = interruptionResumePolicy.pendingInterruptionRequiresWirelessOutput
        let session = AudioSessionManager.shared
        let shouldResume = interruptionResumePolicy.resumeAfterAppActivationIfSafe(
            otherAudioIsPlaying: session.otherAudioIsPlaying,
            currentItemID: currentSong?.id,
            hasActivePhoneCall: session.hasActivePhoneCall
        )
        guard shouldResume else { return false }
        resumeAfterAuthorizedInterruption(source: release.rawValue, requiresWirelessOutput: requiresWirelessOutput)
        return true
    }

    private enum InterruptionRelease: String {
        case appActivation = "app-activation"
        case phoneCallEnded = "phone-call-ended"
    }

    func scheduleAppActivationInterruptionRecovery() {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        // A real hangup may already be waiting for the phone to release audio.
        guard appActivationInterruptionRecoveryTask == nil else { return }
        scheduleInterruptionResumeCheck(after: .appActivation)
    }

    private func scheduleInterruptionResumeCheck(after release: InterruptionRelease, attempt: Int = 0) {
        cancelAppActivationInterruptionRecovery()
        let attemptLimit = release == .phoneCallEnded ? 40 : 4
        guard interruptionResumePolicy.isAwaitingInterruptionEnd,
              attempt < attemptLimit else { return }
        appActivationInterruptionRecoveryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self else { return }
            self.appActivationInterruptionRecoveryTask = nil
            if self.attemptInterruptionResume(after: release) { return }
            guard self.interruptionResumePolicy.isAwaitingInterruptionEnd else { return }
            self.scheduleInterruptionResumeCheck(after: release, attempt: attempt + 1)
        }
    }

    func cancelAppActivationInterruptionRecovery() {
        appActivationInterruptionRecoveryTask?.cancel()
        appActivationInterruptionRecoveryTask = nil
    }

    /// HFP 抢占结束(对方录音结束, 蓝牙回到 A2DP)后续播挂起的播放。
    /// 挂起票据一次性消费; 恢复只在用户播放意图未变、没有待决系统中断、
    /// 且输出仍在蓝牙上时发生 —— 蓝牙在挂起期间断开的话, 票据作废,
    /// 绝不落到扬声器外放。返回 true 表示本次通知已被恢复动作消费。
    @discardableResult
    private func attemptBluetoothHFPDeferredResume() -> Bool {
        guard bluetoothHFPSuspendedSongID != nil else { return false }
        guard !AudioSessionManager.shared.hasActivePhoneCall else { return false }
        let output = Self.interruptionOutput
        let decision = BluetoothPlaybackRecoveryPolicy.deferredResumeDecision(
            hasTicket: true,
            currentRouteIsBluetoothHFP: output == .handsFree,
            currentRouteIsBluetooth: output != .other,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended,
            isAwaitingInterruptionEnd: interruptionResumePolicy.isAwaitingInterruptionEnd,
            isPlaybackActuallyActive: isPlaybackActuallyActive,
            suspendedItemMatchesCurrent: bluetoothHFPSuspendedSongID == currentSong?.id,
            supportsAutomaticRecovery: !isCastingMode
        )
        switch decision {
        case .wait:
            return false
        case .discard:
            clearBluetoothHFPDeferredResume()
            return false
        case .resume:
            clearBluetoothHFPDeferredResume()
            plog("🎧 Bluetooth HFP preemption ended — resuming authorized playback")
            if !isAppleMusicMode,
               !isLiveRadio,
               !isSystemMediaPlaybackActive {
                seek(
                    to: pendingRecoveryTime,
                    startPlaying: true,
                    isRecovery: true,
                    isConfigurationRecovery: true
                )
            } else {
                resumeCurrentPlayback(registeringUserIntent: false)
            }
            scheduleAuthorizedResumeVerification(requiresWirelessOutput: true)
            return true
        }
    }

    /// A route change normally wakes the authorized HFP ticket, but iOS does not
    /// guarantee one after the recording app releases the profile. Poll a bounded
    /// number of times so an authorized resume cannot hang indefinitely.
    private func scheduleBluetoothHFPResumeWatchdog(attempt: Int = 0) {
        bluetoothHFPResumeWatchdogTask?.cancel()
        guard let songID = bluetoothHFPSuspendedSongID else { return }
        guard attempt < 20 else {
            bluetoothHFPResumeWatchdogTask = nil
            // A connected hands-free route can still release to music later.
            // An absent accessory must not revive this item on a future reconnect.
            if Self.interruptionOutput == .other { pause() }
            return
        }
        bluetoothHFPResumeWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self,
                  self.bluetoothHFPSuspendedSongID == songID else { return }
            self.bluetoothHFPResumeWatchdogTask = nil
            if self.attemptBluetoothHFPDeferredResume() { return }
            guard self.bluetoothHFPSuspendedSongID == songID else { return }
            self.scheduleBluetoothHFPResumeWatchdog(attempt: attempt + 1)
        }
    }

    private func clearBluetoothHFPDeferredResume() {
        bluetoothHFPSuspendedSongID = nil
        bluetoothHFPResumeWatchdogTask?.cancel()
        bluetoothHFPResumeWatchdogTask = nil
    }

    /// 来电这类系统中断结束后的续播补救。
    ///
    /// 蓝牙车机挂断电话后要一两秒才从通话档切回音乐档，系统的「可以续播」往往先到：
    /// 这时启动引擎会被拒，或者刚启动线路就换了，结果是停在原地并报「无法播放此曲目」，
    /// 之后再没有人重试，只有切歌重建管线才恢复。这里在续播后隔一会儿核对一次，
    /// 没放起来、用户也没改主意，就从原位置重建管线再试，次数有上限。
    private func scheduleAuthorizedResumeVerification(requiresWirelessOutput: Bool, attempt: Int = 0) {
        authorizedResumeVerificationTask?.cancel()
        authorizedResumeVerificationTask = nil
        guard attempt < Self.authorizedResumeVerificationAttemptLimit,
              let songID = currentSong?.id,
              !isAppleMusicMode, !isLiveRadio, !isCastingMode, !isSystemMediaPlaybackActive else { return }
        authorizedResumeVerificationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }
            guard let self else { return }
            self.authorizedResumeVerificationTask = nil
            guard self.currentSong?.id == songID,
                  self.interruptionResumePolicy.playbackIsIntended,
                  !self.interruptionResumePolicy.isAwaitingInterruptionEnd,
                  self.bluetoothHFPSuspendedSongID == nil,
                  !self.isAppleMusicMode, !self.isLiveRadio, !self.isCastingMode,
                  !self.isSystemMediaPlaybackActive,
                  !self.isPlaybackActuallyActive else { return }
            // 还在加载、缓冲，或者线路还停在通话档：这一轮不动，下一轮再看。
            let output = Self.interruptionOutput
            if self.isLoading
                || self.isRemotePlaybackBuffering
                || AudioSessionManager.shared.hasActivePhoneCall
                || output == .handsFree
                || (requiresWirelessOutput && output != .wirelessMusic) {
                self.scheduleAuthorizedResumeVerification(requiresWirelessOutput: requiresWirelessOutput, attempt: attempt + 1)
                return
            }
            let position = self.needsPlaybackRecovery ? self.pendingRecoveryTime : self.currentTime
            plog("🔁 Authorized resume did not start; rebuilding at \(position) attempt=\(attempt + 1)")
            if self.lastPlaybackError == String(localized: "playback_error_decode") {
                self.errorDismissTask?.cancel()
                self.errorDismissTask = nil
                self.lastPlaybackError = nil
            }
            self.seek(to: position, startPlaying: true, isRecovery: true)
            self.scheduleAuthorizedResumeVerification(requiresWirelessOutput: requiresWirelessOutput, attempt: attempt + 1)
        }
    }

    private func cancelPendingConfigurationRecovery() {
        configurationRecoveryTask?.cancel()
        configurationRecoveryTask = nil
        configurationRecoveryPendingSongID = nil
    }

    var hasConfigurationRecoveryActivityEvidence: Bool {
        guard let evidence = configurationRecoveryActivityEvidence,
              evidence.itemID == currentSong?.id else { return false }
        return evidence.rebuildPlayID.map { $0 == playID } ?? true
    }

    var hasMusicVideoSeekActivityEvidence: Bool {
        guard let evidence = musicVideoSeekActivityEvidence else { return false }
        return evidence.itemID == currentSong?.id
            && evidence.playID == playID
            && evidence.observerGeneration == musicVideoObserverGeneration
            && isSystemMediaPlaybackActive
    }

    func registerPlayIntent() {
        // Resume also lands here while the current item is still loading, so
        // an in-flight rate negotiation must survive it. A new track retires
        // the old negotiation through its own request and the playID guard.
        pendingRadioResolutionID = nil
        playbackSessionRestoreLifecycle.supersedeForPlaybackIntent()
        cancelAppActivationInterruptionRecovery()
        cancelPendingConfigurationRecovery()
        configurationRecoveryActivityEvidence = nil
        musicVideoSeekActivityEvidence = nil
        pendingSystemAudioSeek = nil
        pendingMusicVideoPlayID = nil
        clearBluetoothHFPDeferredResume()
        authorizedResumeVerificationTask?.cancel()
        interruptionResumePolicy.registerPlayIntent()
        castingCommandGeneration &+= 1
    }

    func registerPauseOrStopIntent() {
        audioEngine.cancelHardwareSampleRatePreparation()
        #if os(macOS)
        if let configuration = outputPipelineConfiguration,
           configuration.playID == playID {
            decodingTask?.cancel()
            seekTask?.cancel()
            isLoading = false
        }
        #endif
        pendingRadioResolutionID = nil
        playbackSessionRestoreLifecycle.completeForPauseOrStopIntent()
        cancelAppActivationInterruptionRecovery()
        cancelPendingConfigurationRecovery()
        configurationRecoveryActivityEvidence = nil
        musicVideoSeekActivityEvidence = nil
        pendingSystemAudioSeek = nil
        pendingMusicVideoPlayID = nil
        clearBluetoothHFPDeferredResume()
        authorizedResumeVerificationTask?.cancel()
        interruptionResumePolicy.registerPauseOrStopIntent()
        castingCommandGeneration &+= 1
        invalidateAutomaticAdvance(reason: "pause-or-stop")
        let appleMusic = AppServices.shared.appleMusic
        if activeAppleMusicRequestID != nil || appleMusic.activePlaybackRequestID != nil {
            _ = appleMusic.pauseAppleMusic()
        }
    }

    func invalidateInterruptionResumePreservingIntent() {
        cancelAppActivationInterruptionRecovery()
        clearBluetoothHFPDeferredResume()
        authorizedResumeVerificationTask?.cancel()
        configurationRecoveryActivityEvidence = nil
        musicVideoSeekActivityEvidence = nil
        pendingMusicVideoPlayID = nil
        interruptionResumePolicy.invalidatePendingResumePreservingIntent()
    }

    @discardableResult
    func beginAutomaticAdvanceTransport(
        itemID: String,
        reason: String
    ) -> PlaybackAdvanceTicket {
        let ticket = playbackAdvancePolicy.beginTransport(itemID: itemID)
        localPipelineAdvanceTicket = ticket
        plog("🎫 auto-advance transport began reason=\(reason) generation=\(ticket.generation) ticket=\(ticket.id.uuidString.prefix(8))")
        return ticket
    }

    func invalidateAutomaticAdvance(reason: String) {
        let oldGeneration = playbackAdvancePolicy.generation
        playbackAdvancePolicy.invalidate()
        plog("🚫 auto-advance invalidated reason=\(reason) generation=\(oldGeneration)->\(playbackAdvancePolicy.generation)")
    }

    func preparedAutomaticAdvanceTicket(itemID: String) -> PlaybackAdvanceTicket? {
        playbackAdvancePolicy.prepareSuccessor(itemID: itemID)
    }

    func automaticAdvanceDecision(
        for ticket: PlaybackAdvanceTicket,
        trigger: String,
        consume: Bool,
        transportIsActive explicitTransportIsActive: Bool? = nil
    ) -> PlaybackAdvanceDecision {
        let intended = interruptionResumePolicy.playbackIsIntended
        let transportIsActive = explicitTransportIsActive
            ?? (isPlaying && audioEngine.isActuallyPlaying)
        let decision: PlaybackAdvanceDecision
        if consume {
            decision = playbackAdvancePolicy.consume(
                ticket,
                currentItemID: currentSong?.id,
                playbackIsIntended: intended,
                transportIsActive: transportIsActive
            )
        } else {
            decision = playbackAdvancePolicy.decision(
                for: ticket,
                currentItemID: currentSong?.id,
                playbackIsIntended: intended,
                transportIsActive: transportIsActive
            )
        }
        if decision == .accepted {
            plog("✅ auto-advance accepted trigger=\(trigger) generation=\(ticket.generation) ticket=\(ticket.id.uuidString.prefix(8))")
        } else {
            plog("🛡️ dropped stale playback completion trigger=\(trigger) reason=\(decision.rawValue) ticketGeneration=\(ticket.generation) activeGeneration=\(playbackAdvancePolicy.generation)")
        }
        return decision
    }

    func isLocalTransportStartAuthorized(
        playID id: UUID,
        itemID: String,
        trigger: String,
        expectedTicket: PlaybackAdvanceTicket? = nil
    ) -> Bool {
        guard playID == id,
              let ticket = playbackAdvancePolicy.activeTicket,
              ticket.itemID == itemID,
              expectedTicket.map({ $0 == ticket }) ?? true else {
            plog("🛡️ prevented local transport start trigger=\(trigger) reason=stale-transport")
            return false
        }
        let decision = playbackAdvancePolicy.decision(
            for: ticket,
            currentItemID: currentSong?.id,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended,
            // This is a pre-start identity/intent check. A render node cannot
            // be active until after this decision authorizes play().
            transportIsActive: true
        )
        guard decision == .accepted else {
            plog("🛡️ prevented local transport start trigger=\(trigger) reason=\(decision.rawValue) generation=\(ticket.generation)")
            return false
        }
        return true
    }

    /// Validates an explicitly selected transport while its async ownership
    /// handoff is still in flight and before currentSong is installed.
    func isPendingTransportStartAuthorized(
        playID id: UUID,
        itemID: String,
        trigger: String,
        expectedTicket: PlaybackAdvanceTicket
    ) -> Bool {
        guard playID == id,
              playbackAdvancePolicy.activeTicket == expectedTicket else {
            plog("🛡️ prevented pending transport start trigger=\(trigger) reason=stale-transport")
            return false
        }
        let decision = playbackAdvancePolicy.decision(
            for: expectedTicket,
            currentItemID: itemID,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended,
            transportIsActive: true
        )
        guard decision == .accepted else {
            plog("🛡️ prevented pending transport start trigger=\(trigger) reason=\(decision.rawValue) generation=\(expectedTicket.generation)")
            return false
        }
        return true
    }

    func syncPlaybackProgressFromEngine() {
        if isSystemMediaPlaybackActive {
            let seconds = activeSystemMediaPlayer?.currentTime().seconds ?? currentTime
            guard seconds.isFinite else { return }
            currentTime = max(0, seconds)
            return
        }
        guard !isAppleMusicMode, !isLiveRadio, !isCastingMode else { return }
        let decision = localPlaybackClockDecision(isTransitioning: isCrossfading)
        guard let engineTime = decision.visibleTime else { return }
        currentTime = max(0, engineTime)
    }

    func localPlaybackClockDecision(
        isTransitioning: Bool
    ) -> CrossfadePlaybackClockDecision {
        guard remotePlaybackBufferingStartedAt == nil else {
            return CrossfadePlaybackClockDecision(visibleTime: nil, shouldRunTrackEndWatchdog: false)
        }
        let primaryNodeTime: TimeInterval?
        let incomingNodeTime: TimeInterval?
        switch PlaybackClockReadPolicy.target(isTransitioning: isTransitioning) {
        case .primary:
            primaryNodeTime = audioEngine.currentTime
            incomingNodeTime = nil
        case .incoming:
            primaryNodeTime = nil
            incomingNodeTime = audioEngine.crossfadeCurrentTime
        }
        return CrossfadePlaybackClockPolicy.decision(
            currentTime: currentTime,
            primaryNodeTime: primaryNodeTime,
            incomingNodeTime: incomingNodeTime,
            isTransitioning: isTransitioning
        )
    }

    func toggleMusicVideoMode() {
        Task { await setMusicVideoModeEnabled(!isMusicVideoModeEnabled) }
    }

    /// 资料库「MV」分类里点播:先打开 MV 模式再装队列,带同名 MV 的歌一开播就出画面,
    /// 不用先放一段声音再切成视频。点的正是当前这首时只换队列,再把它切成 MV。
    func playMusicVideos(
        queueIDs ids: [String],
        startingAt index: Int,
        order: LargeQueueRequestOrder = .rotatedToStart,
        caller: String = #fileID,
        callerLine: Int = #line
    ) async {
        guard ids.indices.contains(index) else { return }
        let isAlreadyCurrent = currentSong?.id == ids[index]
        if !isAlreadyCurrent, !isMusicVideoModeEnabled {
            isMusicVideoModeEnabled = true
        }
        await play(queueIDs: ids, startingAt: index, order: order, playableOnly: false, startsAtChosenSong: true, caller: caller, callerLine: callerLine)
        if isAlreadyCurrent, !isMusicVideoModeEnabled {
            await setMusicVideoModeEnabled(true)
        }
    }

    func setMusicVideoModeEnabled(_ enabled: Bool) async {
        guard enabled != isMusicVideoModeEnabled else { return }
        guard let song = currentSong else {
            isMusicVideoModeEnabled = enabled
            return
        }
        // 独立 MV 不受模式开关影响(始终走视频管线), 只记开关不重启播放。
        if song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song) {
            isMusicVideoModeEnabled = enabled
            return
        }
        guard enabled == false || canPlayMusicVideo else {
            // UI 只在 canPlayMusicVideo 时展示开关, 走到这里说明状态刚变
            // (歌切走 / 进投屏), 静默忽略即可, 弹连接错误反而误导。
            plog("🎞️ MV mode enable ignored: current song has no playable MV")
            return
        }

        let resumeTime = currentTime
        let shouldPlay = isPlaying || isLoading
        isMusicVideoModeEnabled = enabled

        if !shouldPlay {
            // A mode preference change while paused is not a Play command.
            // Disabling an active MV stages same-position audio recovery;
            // enabling MV is applied by the next explicit resume.
            if isMusicVideoPlaybackActive, !enabled {
                await replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: false)
            } else {
                updateNowPlayingInfo()
                updatePlaybackState()
            }
            return
        }

        await play(song: song)
        if resumeTime > 0 {
            await waitForPlaybackPipelineSettled()
            seek(to: resumeTime, startPlaying: shouldPlay)
        }
    }

    private func replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: Bool) async {
        guard let song = currentSong else { return }
        let resumeTime = currentTime
        let shouldPlay = isPlaying || isLoading
        let previousMode = isMusicVideoModeEnabled

        isMusicVideoModeEnabled = false
        if !shouldPlay {
            registerPauseOrStopIntent()
            stopMusicVideoPlayback(clearPlayer: true)
            decodingTask?.cancel()
            decodingTask = nil
            audioEngine.stopPlayback()
            hasPreparedLocalPlayback = false
            currentSong = song
            currentTime = resumeTime
            pendingRecoveryTime = resumeTime
            needsPlaybackRecovery = true
            isLoading = false
            isPlaying = false
            isAtTrackEnd = false
            if restoreMusicVideoModeAfterPlay {
                isMusicVideoModeEnabled = previousMode
            }
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        if currentItemIsSpokenWord {
            // 有声内容直接开在原处,不先放开头再跳回来。
            rememberSpokenWordPosition(force: true)
            pendingSpokenWordSeekOverride = (song.id, resumeTime)
            pendingSpokenWordResumeSongID = song.id
        }
        await play(song: song)
        if restoreMusicVideoModeAfterPlay {
            isMusicVideoModeEnabled = previousMode
        }
        if resumeTime > 0 {
            await waitForPlaybackPipelineSettled()
            seek(to: resumeTime, startPlaying: shouldPlay)
        }
        if !shouldPlay {
            pause()
        }
    }

    /// 模式切换后恢复进度前, 等播放管线真正就绪(isLoading 清除)再 seek,
    /// 而不是赌一个固定延时 —— 慢源加载超时前 seek 会打在半初始化的管线上。
    private func waitForPlaybackPipelineSettled(maxWait: Duration = .seconds(3)) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: maxWait)
        while isLoading, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    var activeStreamQualityPreference: StreamQualityPreference {
        SourceManager.isCellularStreamQualityActive()
            ? playbackSettings.cellularStreamQuality
            : playbackSettings.wifiStreamQuality
    }

    func applyStreamQualityPreference(_ preference: StreamQualityPreference) async {
        if SourceManager.isCellularStreamQualityActive() {
            if playbackSettings.cellularStreamQuality != preference {
                playbackSettings.cellularStreamQuality = preference
            }
        } else if playbackSettings.wifiStreamQuality != preference {
            playbackSettings.wifiStreamQuality = preference
        }
        invalidatePreparedQueueSuccessor()
        guard let song = currentSong,
              !isLiveRadio,
              !isSystemAudioPlaybackActive,
              !isCastingMode,
              let sourceManager else {
            return
        }
        let newPlan = await sourceManager.transcodePlan(for: song)
        guard currentSong?.id == song.id else { return }
        if newPlan == activeTranscodePlan {
            if isPlaying { prefetchNextSong() }
            return
        }
        let resumeTime = currentTime
        let shouldPlay = isPlaying || isLoading
        if !shouldPlay {
            decodingTask?.cancel()
            decodingTask = nil
            audioEngine.stopPlayback()
            hasPreparedLocalPlayback = false
            activeTranscodePlan = newPlan
            currentTime = resumeTime
            pendingRecoveryTime = resumeTime
            needsPlaybackRecovery = true
            isLoading = false
            isPlaying = false
            isAtTrackEnd = false
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        await play(song: song)
        guard currentSong?.id == song.id else { return }
        if resumeTime > 0 {
            await waitForPlaybackPipelineSettled(maxWait: .seconds(15))
            guard currentSong?.id == song.id else { return }
            seek(to: resumeTime, startPlaying: true)
        }
    }

    func preferredSystemAudioProfile(
        for song: Song,
        url: URL
    ) async -> ISOBaseMediaAudioProfile? {
        guard song.cueStartTime == nil,
              song.cueEndTime == nil,
              song.appliedPlaybackRange == nil,
              [.m4a, .mp4, .alac].contains(song.fileFormat),
              !OfflineCompactArtifact.isCompactURL(url),
              !SourceManager.isTranscodedStreamURL(url),
              song.fileSize > 0 else { return nil }

        let profile: ISOBaseMediaAudioProfile?
        if url.isFileURL {
            profile = await Task.detached(priority: .userInitiated) {
                Self.readPreferredSystemAudioProfile(
                    from: url,
                    fileSize: song.fileSize
                )
            }.value
            if let profile { recordInspectedContainerCodec(sampleEntry: profile.codecFourCC, for: song) }
        } else if sourceManager != nil || isExternalURLItem(song) {
            do {
                let profiles = try await ISOBaseMediaAudioProfileParser.readRemote(fileSize: song.fileSize) { offset, length in
                    try await self.fetchSystemAudioMetadataRange(for: song, url: url, offset: offset, length: length)
                }
                if let audio = profiles.first {
                    recordInspectedContainerCodec(sampleEntry: audio.codecFourCC, for: song)
                }
                profile = profiles.first(where: \.prefersSystemMediaPlayback)
            } catch {
                plog("System audio profile probe fell back to PCM: \(error.localizedDescription)")
                profile = nil
            }
        } else {
            profile = nil
        }
        return profile?.prefersSystemMediaPlayback == true ? profile : nil
    }

    /// 开播前读到了音轨描述, 而这首歌的编码还没读过(Navidrome 这类接口不给编码的源):
    /// 顺手记到歌上, 播放页与列表的音质标签不用等后台回填。
    private func recordInspectedContainerCodec(sampleEntry fourCC: String, for song: Song) {
        guard !song.isStreamDescriptor,
              let codec = ContainerAudioCodecPolicy.codec(sampleEntry: fourCC),
              ContainerAudioCodecPolicy.isUnread(format: song.fileFormat, audioCodec: song.audioCodec),
              let stored = ContainerAudioCodecPolicy.inspectedCodec(codec, container: song.fileFormat) else {
            return
        }
        if currentSong?.id == song.id {
            currentSong?.audioCodec = stored
        }
        if let queueIndex = queueEntries.firstIndex(where: { $0.song.id == song.id }) {
            queueEntries[queueIndex].song.audioCodec = stored
        }
        if let library, var storedSong = library.storedSong(id: song.id),
           ContainerAudioCodecPolicy.isUnread(format: storedSong.fileFormat, audioCodec: storedSong.audioCodec) {
            storedSong.audioCodec = stored
            library.replaceSong(storedSong)
        }
        updatePlaybackState()
        plog("🎵 Container codec for '\(song.title)' read at playback: \(codec.rawValue)")
    }

    private func fetchSystemAudioMetadataRange(
        for song: Song,
        url: URL,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        if isExternalURLItem(song),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return try await SourceManager.fetchRemoteMetadataRange(
                url: url,
                offset: offset,
                length: length,
                intent: .bulkBounded
            )
        }
        guard let sourceManager else {
            throw SourceError.connectionFailed("Audio metadata source unavailable")
        }
        // The queue prefetch already fetched the head and tail these probes
        // read; asking the server again would delay the start.
        if let seeded = await sourceManager.prewarmedBytes(for: song, offset: offset, length: length) {
            return seeded
        }
        return try await sourceManager.fetchMetadataRange(
            for: song,
            offset: offset,
            length: length,
            intent: .bulkBounded
        )
    }

    private nonisolated static func readPreferredSystemAudioProfile(
        from url: URL,
        fileSize declaredSize: Int64
    ) -> ISOBaseMediaAudioProfile? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let actualSize = (try? handle.seekToEnd()).map(Int64.init(clamping:)) ?? declaredSize
        guard actualSize > 0 else { return nil }
        let byteCount = min(
            Int64(RemoteMetadataReadPolicy.maximumHeadByteCount),
            actualSize
        )
        try? handle.seek(toOffset: 0)
        guard let head = try? handle.read(upToCount: Int(byteCount)) else { return nil }
        var profiles = ISOBaseMediaAudioProfileParser.parse(head: head)
        if profiles.isEmpty, byteCount < actualSize {
            try? handle.seek(toOffset: UInt64(actualSize - byteCount))
            if let tail = try? handle.read(upToCount: Int(byteCount)) {
                profiles = ISOBaseMediaAudioProfileParser.parse(head: head, tail: tail)
            }
        }
        return profiles.first(where: \.prefersSystemMediaPlayback) ?? profiles.first
    }

    private func startSystemAudioPlaybackIfPreferred(
        for song: Song,
        url: URL,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        playsImportedLibraryFile: Bool = false,
        openingPosition requestedOpeningPosition: TimeInterval? = nil
    ) async -> Bool {
        let requestedPlaybackRate = self.requestedPlaybackRate(for: song)
        let nativePodcastAudio = !playsImportedLibraryFile
            && prefersNativePodcastAudioPlayback(for: song, url: url)
        if !playsImportedLibraryFile {
            guard nativePodcastAudio || abs(requestedPlaybackRate - 1) < 0.001 else { return false }
            guard requestedPitchSemitones(for: song) == 0 else { return false }
            guard !isKaraokeSessionActive else { return false }
        }
        let profile: ISOBaseMediaAudioProfile?
        if nativePodcastAudio || playsImportedLibraryFile {
            profile = nil
        } else {
            guard let preferred = await preferredSystemAudioProfile(for: song, url: url) else { return false }
            profile = preferred
        }
        guard playID == id,
              isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: playsImportedLibraryFile ? "apple-music-imported-file-start" : "system-multichannel-audio-start"
              ) else { return false }

        var loader: SystemAudioStreamingLoader?
        let asset: AVURLAsset
        if nativePodcastAudio {
            do {
                asset = AVURLAsset(url: try await PodcastNetwork.reachableURL(for: url))
            } catch {
                guard playID == id else { return false }
                suspendPlaybackAfterFailure(reason: "podcast-audio-url-unavailable", message: error.localizedDescription)
                return true
            }
        } else if url.scheme == SourceManager.cloudStreamingScheme {
            guard let manager = sourceManager,
                  let inputSource = try? await manager.makeStreamingInputSource(
                    for: song,
                    cacheEnabled: playbackSettings.audioCacheEnabled,
                    expectedStreamEpoch: sourceStreamEpoch
                  ),
                  let cloudInput = inputSource as? CloudInputSourceObjC else {
                return false
            }
            let candidate = SystemAudioStreamingLoader(inputSource: cloudInput, fileExtension: "m4a")
            guard let streamingAsset = candidate.makeAsset() else {
                candidate.invalidate()
                return false
            }
            loader = candidate
            asset = streamingAsset
        } else if url.scheme == "http" || url.scheme == "https" {
            guard let inputSource = await makeHTTPStreamingInputSource(
                for: song,
                url: url,
                sourceStreamEpoch: sourceStreamEpoch
            ), let cloudInput = inputSource as? CloudInputSourceObjC else {
                return false
            }
            let candidate = SystemAudioStreamingLoader(inputSource: cloudInput, fileExtension: "m4a")
            guard let streamingAsset = candidate.makeAsset() else {
                candidate.invalidate()
                return false
            }
            loader = candidate
            asset = streamingAsset
        } else {
            asset = AVURLAsset(url: url)
        }

        guard playID == id else {
            loader?.invalidate()
            return false
        }
        _ = AudioSessionManager.shared.activatePlaybackSession()
        stopMusicVideoPlayback(clearPlayer: true)
        let item = AVPlayerItem(asset: asset)
        item.allowedAudioSpatializationFormats = .multichannel
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = audioEngine.userVolume
        player.defaultRate = requestedPlaybackRate
        let openingPosition = nativePodcastAudio ? spokenWordOpeningPosition(for: song) : requestedOpeningPosition
        if nativePodcastAudio { item.audioTimePitchAlgorithm = .timeDomain }
        if let openingPosition { Self.seekBeforeStart(player, to: openingPosition) }
        systemAudioPlayer = player
        systemAudioStreamingLoader = loader
        systemAudioUsesNativePodcastStream = nativePodcastAudio
        systemAudioFallbackContext = (song, url, sourceStreamEpoch)
        systemAudioPlaybackDidStart = false
        pendingSystemAudioSeek = nil
        isSystemAudioPlaybackActive = true
        isAtTrackEnd = false
        currentTime = openingPosition ?? 0
        duration = song.duration.sanitizedDuration
        isLoading = true
        isPlaying = false
        hasPreparedLocalPlayback = false
        activeDecoderKind = .native
        configureMusicVideoObservers(for: player, playID: id)
        if let profile {
            plog("System multichannel audio: codec=\(profile.codecFourCC) channels=\(profile.channelCount) transport=AVPlayer")
        } else if playsImportedLibraryFile {
            plog("Apple Music imported file: transport=AVPlayer")
        } else {
            plog("Podcast video audio: transport=AVPlayer direct-stream")
        }

        player.play()
        armSystemAudioStartupWatchdog(player: player, playID: id)
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
        return true
    }

    private func markSystemAudioPlaybackStarted(player: AVPlayer, playID id: UUID) {
        guard playID == id,
              isSystemAudioPlaybackActive,
              systemAudioPlayer === player,
              !systemAudioPlaybackDidStart,
              let song = currentSong,
              isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "system-multichannel-audio-playing"
              ) else { return }
        systemAudioPlaybackDidStart = true
        if pendingSystemAudioSeek?.playID == id {
            pendingSystemAudioSeek = nil
        }
        systemAudioStartupWatchdog?.cancel()
        systemAudioStartupWatchdog = nil
        isLoading = false
        isPlaying = true
        clearPendingPlaybackRecovery()
        library?.recordPlayback(of: song.id)
        ScrobbleService.shared.handlePlaybackStarted(song: song)
        PlayHistoryStore.shared.beginSession(song: song)
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
    }

    func armSystemAudioStartupWatchdog(player: AVPlayer, playID id: UUID) {
        systemAudioStartupWatchdog?.cancel()
        systemAudioStartupWatchdog = Task { @MainActor [weak self, weak player] in
            do {
                try await Task.sleep(for: .seconds(Self.firstBufferTimeoutSeconds))
            } catch {
                return
            }
            guard let self,
                  let player,
                  self.playID == id,
                  self.systemAudioPlayer === player,
                  self.isSystemAudioPlaybackActive,
                  !self.systemAudioPlaybackDidStart,
                  self.interruptionResumePolicy.playbackIsIntended else { return }
            await self.fallbackSystemAudioToPCM(
                playID: id,
                error: CocoaError(.fileReadUnknown)
            )
        }
    }

    func fallbackSystemAudioToPCM(playID id: UUID, error: Error?) async {
        guard playID == id,
              isSystemAudioPlaybackActive,
              let fallback = systemAudioFallbackContext,
              currentSong?.id == fallback.song.id else { return }

        let pendingSeek = pendingSystemAudioSeek.flatMap { pending in
            pending.playID == id && pending.songID == fallback.song.id ? pending : nil
        }
        syncPlaybackProgressFromEngine()
        let resumeTime = max(0, pendingSeek?.time ?? currentTime)
        let alreadyRecordedPlaybackStart = systemAudioPlaybackDidStart
        let shouldResume = pendingSeek?.shouldStart
            ?? interruptionResumePolicy.playbackIsIntended
        if systemAudioUsesNativePodcastStream, let error {
            suspendPlaybackPreservingSelection(reason: "podcast-audio-stream-unavailable", resumeTime: resumeTime)
            showPlaybackError(error.localizedDescription, automaticallyDismiss: false)
            return
        }
        if appleMusicImportedFilePlaybackSongID == fallback.song.id {
            await handAppleMusicImportedFileToMusicKit(
                fallback.song,
                playID: id,
                resumeTime: resumeTime,
                shouldResume: shouldResume,
                error: error
            )
            return
        }
        plog(
            "System multichannel playback unavailable; using PCM fallback at "
                + "\(String(format: "%.2f", resumeTime))s: "
                + (error?.localizedDescription ?? "-")
        )
        stopMusicVideoPlayback(clearPlayer: true)
        guard playID == id, currentSong?.id == fallback.song.id else { return }

        guard shouldResume else {
            isLoading = false
            isPlaying = false
            pendingRecoveryTime = resumeTime
            needsPlaybackRecovery = resumeTime > 0
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }

        isLoading = true
        isPlaying = false
        await playFromURL(
            song: fallback.song,
            url: fallback.url,
            playID: id,
            sourceStreamEpoch: fallback.streamEpoch,
            bypassSystemMediaPlayback: true,
            shouldRecordPlaybackStart: !alreadyRecordedPlaybackStart
        )
        guard playID == id,
              currentSong?.id == fallback.song.id,
              interruptionResumePolicy.playbackIsIntended else { return }
        if resumeTime > 0, isPlaying, !isLoading {
            seek(to: resumeTime, startPlaying: true, isRecovery: true)
        }
    }

    /// 起播前就把播放器放到续播位置。用不带回调的那个 seek:带回调的在条目还没就绪时会直接抛异常;
    /// 放在同步函数里调,免得在 async 上下文里被解析成要 await 的那个版本。
    private static func seekBeforeStart(_ player: AVPlayer, to seconds: TimeInterval) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private enum MusicVideoStartResult {
        case started
        case skipped
        case needsAudioFallback
        case cancelled
    }

    private func startMusicVideoPlaybackIfAvailable(for song: Song, playID id: UUID, resumeTime: TimeInterval? = nil) async -> MusicVideoStartResult {
        // 独立 MV(媒体本体是视频)不受全局 MV 模式 / 车机强制音频约束 ——
        // 它没有独立音频可回落; AVPlayer 播它的音轨在车机路由下同样出声,
        // 强行走音频管线反而要 SFB 硬解视频容器(不可靠)。
        // 有声内容的视频(#365)听播放页上的选择,见 `usesVideoPipeline(for:)`。
        let isPodcastEpisode = PodcastPlaybackSong.isEpisode(song)
        guard !isAppleMusicMode,
              !isCastingMode,
              isPodcastEpisode || sourceManager != nil,
              let mvPath = song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              mvPath.isEmpty == false,
              usesVideoPipeline(for: song) else {
            return .skipped
        }

        // mkv/avi 等容器由 resolveVideoAsset 改写成 MP4 后再交给 AVPlayer;
        // 只有带 scheme 的服务端直链仍按原格式判断(见下方 .url 分支)。

        pendingMusicVideoPlayID = id
        defer {
            if pendingMusicVideoPlayID == id {
                pendingMusicVideoPlayID = nil
            }
        }
        do {
            let resolved: MusicVideoPlaybackAsset?
            if isPodcastEpisode {
                if let url = resolvedPodcastVideoURL(for: song) {
                    resolved = .url(try await PodcastNetwork.reachableURL(for: url))
                } else {
                    resolved = nil
                }
            } else if let sourceManager {
                resolved = try await sourceManager.resolveVideoAsset(for: song)
            } else {
                resolved = nil
            }
            guard pendingMusicVideoPlayID == id else { return .cancelled }
            guard let resolved else { return .needsAudioFallback }
            guard playID == id else { return .started }
            guard usesVideoPipeline(for: song) else {
                return .needsAudioFallback
            }
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "music-video-start"
            ) else {
                isLoading = false
                isPlaying = false
                needsPlaybackRecovery = true
                pendingRecoveryTime = currentTime
                updateNowPlayingInfo()
                updatePlaybackState()
                return .cancelled
            }

            _ = AudioSessionManager.shared.activatePlaybackSession()
            stopMusicVideoPlayback(clearPlayer: true)

            let player: AVPlayer
            switch resolved {
            case .url(let url):
                if let format = VideoFormat.from(fileExtension: url.pathExtension),
                   format.isNativelyPlayable == false {
                    plog("🎞️ MV unsupported format \(format.rawValue) for '\(song.title)'")
                    return .needsAudioFallback
                }
                if url.isFileURL, await UbiquitousPlaybackFile.needsDownload(url) {
                    try await downloadFromICloudBeforePlayback(url: url, song: song, playID: id)
                    guard pendingMusicVideoPlayID == id, playID == id else { return .cancelled }
                }
                plog("🎞️ MV playback via URL for '\(song.title)' → \(redactedURL(url))")
                player = AVPlayer(url: url)
            case .streaming(let asset, let loader):
                plog("🎞️ MV playback via streaming loader for '\(song.title)'")
                musicVideoStreamingLoader = loader
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            }
            player.automaticallyWaitsToMinimizeStalling = true
            player.volume = audioEngine.userVolume
            // 倍速跟着播放页走:人声用时域算法(和电视端一样),音乐 MV 用频域。
            // `play()` 按 `defaultRate` 起播,暂停再继续、拖动后接着放都不会掉回原速。
            let isSpokenWordVideo = SpokenWordStore.shared.isSpokenWord(song)
            player.currentItem?.audioTimePitchAlgorithm = isSpokenWordVideo ? .timeDomain : .spectral
            player.defaultRate = requestedPlaybackRate(for: song)
            // 有声内容开在续播位置。这一下要是没落地,第一拍的 `applyPendingSpokenWordResumeIfNeeded` 再跳一次。
            let openingPosition = resumeTime ?? (isSpokenWordVideo ? spokenWordOpeningPosition(for: song) : nil)
            if let openingPosition {
                Self.seekBeforeStart(player, to: openingPosition)
            }
            musicVideoPlayer = player
            isMusicVideoPlaybackActive = true
            isAtTrackEnd = false
            currentTime = openingPosition ?? 0
            duration = song.duration.sanitizedDuration
            isLoading = false
            isPlaying = true
            activeDecoderKind = .native
            configureMusicVideoObservers(for: player, playID: id)

            player.play()
            if resumeTime == nil {
                library?.recordPlayback(of: song.id)
                ScrobbleService.shared.handlePlaybackStarted(song: song)
                PlayHistoryStore.shared.beginSession(song: song)
            }
            updateNowPlayingInfo()
            updateNowPlayingArtworkIfNeeded()
            updatePlaybackState()
            return .started
        } catch {
            guard pendingMusicVideoPlayID == id else { return .cancelled }
            guard playID == id else { return .started }
            plog("🎞️ MV resolve failed for '\(song.title)': \(error.localizedDescription)")
            if isMissingMusicVideoFileError(error) {
                clearStaleMusicVideoReference(for: song)
            }
            return .needsAudioFallback
        }
    }

    private func markMusicVideoAudioFallbackIfNeeded(playID id: UUID) {
        guard playID == id,
              isPlaying,
              !isLoading,
              isMusicVideoModeEnabled,
              !isMusicVideoPlaybackActive,
              currentSong?.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return
        }
        musicVideoAudioFallbackToken = UUID()
    }

    func configureMusicVideoObservers(for player: AVPlayer, playID id: UUID) {
        removeMusicVideoObservers()
        let observerGeneration = musicVideoObserverGeneration
        let advanceTicket = playbackAdvancePolicy.activeTicket
        let interval = CMTime(seconds: Self.timeUpdateInterval, preferredTimescale: 600)
        musicVideoTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            Task { @MainActor [weak self, weak player] in
                guard let self,
                      let player,
                      self.musicVideoObserverGeneration == observerGeneration,
                      self.playID == id,
                      self.activeSystemMediaPlayer === player,
                      self.isSystemMediaPlaybackActive else { return }
                if self.isSystemAudioPlaybackActive,
                   player.timeControlStatus == .playing {
                    self.markSystemAudioPlaybackStarted(player: player, playID: id)
                }
                guard self.isPlaying else { return }
                if time.seconds.isFinite {
                    let previousTime = self.currentTime
                    self.currentTime = time.seconds.sanitizedDuration
                    ScrobbleService.shared.handleProgressTick(playedDelta: Self.timeUpdateInterval)
                    PlayHistoryStore.shared.tick(
                        playedDelta: min(
                            Self.timeUpdateInterval,
                            max(0, self.currentTime - previousTime)
                        )
                    )
                }
                if let item = player.currentItem {
                    let itemDuration = item.duration.seconds
                    if itemDuration.isFinite, itemDuration > 0 {
                        self.applyResolvedMusicVideoDuration(itemDuration, playID: id)
                    }
                }
                // 放画面的有声内容和音频引擎那边一样每拍记位置、跳片尾、更新章节。
                self.runSpokenWordClockTick()
                self.followABRepeatLoop()
            }
        }

        musicVideoTimeControlObservation = player.observe(
            \.timeControlStatus,
            options: [.initial, .new]
        ) { [weak self, weak player] observed, _ in
            guard observed.timeControlStatus == .playing else { return }
            Task { @MainActor [weak self, weak player] in
                guard let self,
                      let player,
                      self.musicVideoObserverGeneration == observerGeneration,
                      self.playID == id,
                      self.systemAudioPlayer === player,
                      self.isSystemAudioPlaybackActive else { return }
                self.markSystemAudioPlaybackStarted(player: player, playID: id)
            }
        }

        // status KVO —— 失败检测不能靠 time observer: 启动即失败(坏容器 /
        // 直链失效)时播放时间从不前进, tick 永远不来, UI 会停在假播放态。
        if let item = player.currentItem {
            let box = MusicVideoItemBox(item)
            musicVideoStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                guard observed.status == .failed else { return }
                let error = observed.error
                Task { @MainActor [weak self] in
                    guard let self,
                          self.musicVideoObserverGeneration == observerGeneration,
                          self.playID == id else { return }
                    await self.handleMusicVideoPlaybackFailure(
                        playID: id,
                        advanceTicket: advanceTicket,
                        error: error,
                        item: box.item
                    )
                }
            }

            musicVideoFailedObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                object: item,
                queue: .main
            ) { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                Task { @MainActor [weak self] in
                    guard let self,
                          self.musicVideoObserverGeneration == observerGeneration,
                          self.playID == id else { return }
                    await self.handleMusicVideoPlaybackFailure(
                        playID: id,
                        advanceTicket: advanceTicket,
                        error: error,
                        item: box.item
                    )
                }
            }
        }

        musicVideoEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.musicVideoObserverGeneration == observerGeneration,
                      self.playID == id else { return }
                self.currentTime = self.duration
                guard let advanceTicket else { return }
                await self.handleTrackEnd(
                    advanceTicket: advanceTicket,
                    trigger: "music-video-end",
                    transportIsActive: self.isPlaying && self.isSystemMediaPlaybackActive
                )
            }
        }
    }

    private final class MusicVideoItemBox: @unchecked Sendable {
        let item: AVPlayerItem
        init(_ item: AVPlayerItem) { self.item = item }
    }

    private func handleMusicVideoPlaybackFailure(
        playID id: UUID,
        advanceTicket: PlaybackAdvanceTicket?,
        error: Error?,
        item: AVPlayerItem?
    ) async {
        guard playID == id, isSystemMediaPlaybackActive else { return }
        if isSystemAudioPlaybackActive {
            await fallbackSystemAudioToPCM(playID: id, error: error)
            return
        }
        if let song = currentSong {
            plog("🎞️ MV playback failed for '\(song.title)': \(error?.localizedDescription ?? "-")")
            if isMissingMusicVideoPlaybackError(error, item: item) {
                clearStaleMusicVideoReference(for: song)
            }
        }
        // 有声内容的视频放不起来时只放声音接着听(这一条先不再试画面),不报错也不跳走。
        if let song = currentSong,
           song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song),
           SpokenWordStore.shared.isSpokenWord(song),
           spokenWordVideoSupportsAudioOnly(song) {
            plog("🎞️ Spoken word video failed for '\(song.title)'; continuing with audio only")
            spokenWordVideoFailedSongID = song.id
            await replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: true)
            return
        }
        showPlaybackError(String(localized: "playback_error_decode"))
        // 独立 MV 没有独立音频可回落, 单个文件坏也不该连坐关掉全局
        // MV 模式 —— 停掉后跳下一首。
        if currentSong?.isStandaloneMusicVideo == true {
            guard let advanceTicket else { return }
            await autoAdvanceAfterFailure(
                advanceTicket: advanceTicket,
                trigger: "music-video-failure",
                transportIsActive: isPlaying && isSystemMediaPlaybackActive
            )
            return
        }
        isMusicVideoModeEnabled = false
        await replayCurrentSongAsAudio(restoreMusicVideoModeAfterPlay: false)
    }

    private func isMissingMusicVideoFileError(_ error: Error) -> Bool {
        if case SourceError.fileNotFound = error { return true }
        if case SourceError.pathNotFound = error { return true }
        if case CloudDriveError.fileNotFound = error { return true }
        if case CloudDriveError.apiError(let code, _) = error, code == 404 || code == 410 { return true }

        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) {
            return true
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileNoSuchFileError {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMissingMusicVideoFileError(underlying)
        }

        return false
    }

    private func isMissingMusicVideoPlaybackError(_ error: Error?, item: AVPlayerItem?) -> Bool {
        if let error, isMissingMusicVideoFileError(error) { return true }
        return item?.errorLog()?.events.contains { event in
            event.errorStatusCode == 404 || event.errorStatusCode == 410
        } == true
    }

    private func clearStaleMusicVideoReference(for song: Song) {
        guard song.mvPath != nil else { return }
        // 独立 MV 的 mvPath 就是文件本身 —— 404 意味着整首歌已不存在,
        // 清 mvPath 只会把它变成解不开的"音频", 留给下次扫描整体移除。
        guard !song.isStandaloneMusicVideo, !PodcastPlaybackSong.isVideoEpisode(song) else { return }
        library?.updateMusicVideoReference(songID: song.id, mvPath: nil)
        if currentSong?.id == song.id {
            currentSong?.mvPath = nil
        }
    }

    private func removeMusicVideoObservers() {
        musicVideoObserverGeneration &+= 1
        musicVideoSeekActivityEvidence = nil
        if let observer = musicVideoTimeObserver, let player = activeSystemMediaPlayer {
            player.removeTimeObserver(observer)
        }
        musicVideoTimeObserver = nil
        if let observer = musicVideoEndObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        musicVideoEndObserver = nil
        musicVideoStatusObservation?.invalidate()
        musicVideoStatusObservation = nil
        musicVideoTimeControlObservation?.invalidate()
        musicVideoTimeControlObservation = nil
        if let observer = musicVideoFailedObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        musicVideoFailedObserver = nil
    }

    func stopMusicVideoPlayback(clearPlayer: Bool) {
        guard musicVideoPlayer != nil
                || systemAudioPlayer != nil
                || isSystemMediaPlaybackActive
                || musicVideoStreamingLoader != nil
                || systemAudioStreamingLoader != nil else { return }
        activeSystemMediaPlayer?.pause()
        systemAudioStartupWatchdog?.cancel()
        systemAudioStartupWatchdog = nil
        removeMusicVideoObservers()
        if clearPlayer {
            musicVideoPlayer?.replaceCurrentItem(with: nil)
            musicVideoPlayer = nil
            musicVideoStreamingLoader?.invalidate()
            musicVideoStreamingLoader = nil
            systemAudioPlayer?.replaceCurrentItem(with: nil)
            systemAudioPlayer = nil
            systemAudioStreamingLoader?.invalidate()
            systemAudioStreamingLoader = nil
            systemAudioFallbackContext = nil
            pendingSystemAudioSeek = nil
        }
        isMusicVideoPlaybackActive = false
        isSystemAudioPlaybackActive = false
        systemAudioUsesNativePodcastStream = false
        systemAudioPlaybackDidStart = false
    }

    func showPlaybackError(_ message: String, automaticallyDismiss: Bool = true) {
        lastPlaybackError = message
        errorDismissTask?.cancel()
        errorDismissTask = nil
        guard automaticallyDismiss else { return }
        let requestID = playID
        errorDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self,
                  PlaybackErrorDismissalPolicy.shouldDismiss(
                    requestID: requestID,
                    activeRequestID: self.playID,
                    scheduledMessage: message,
                    currentMessage: self.lastPlaybackError,
                    isCancelled: Task.isCancelled
                  ) else { return }
            self.lastPlaybackError = nil
            self.errorDismissTask = nil
        }
    }

    func beginPlaybackErrorScope() {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        lastPlaybackError = nil
        clearPendingSourceSkip()
    }

    private func clearPendingSourceSkip() {
        pendingSourceSkipTask?.cancel()
        pendingSourceSkipTask = nil
        if pendingSourceSkip != nil { pendingSourceSkip = nil }
    }

    /// 整个来源暂时放不了(目前只有云盘本月下载流量用完):队列后面还有别的来源、或本机有
    /// 完整音频的歌时,停在这首把原因和倒计时摆出来,到点跳过这个来源没缓存的歌;暂停、换歌、
    /// 点「取消」都会作废。后面没有能播的就只说明原因。同一来源这一轮倒数过就直接跳。
    func handleUnavailableSourceFailure(song: Song, reason: String) async {
        isLoading = false
        substituteQueuedCopies(fromUnavailableSource: song.sourceID)
        guard hasPlayableSuccessor(skippingSourceID: song.sourceID) else {
            suspendPlaybackAfterFailure(reason: "unavailable-source-no-alternative", message: reason)
            return
        }
        if acknowledgedSkippedSourceIDs.contains(song.sourceID) {
            plog("⏭️ Source \(song.sourceID.prefix(8)) still unavailable; skipping without countdown")
            await autoAdvanceAfterFailure(skippingSourceID: song.sourceID, trigger: "unavailable-source-repeat")
            return
        }
        clearPendingSourceSkip()
        let skip = PendingSourceSkip(
            sourceID: song.sourceID,
            songID: song.id,
            reason: reason,
            secondsRemaining: PendingSourceSkip.countdownSeconds
        )
        pendingSourceSkip = skip
        showPlaybackError(skip.message, automaticallyDismiss: false)
        republishNowPlayingSurfaces()
        plog("⏳ Source \(song.sourceID.prefix(8)) unavailable; skipping its songs in \(skip.secondsRemaining)s")
        pendingSourceSkipTask = Task { @MainActor [weak self] in
            var remaining = skip.secondsRemaining
            while remaining > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.pendingSourceSkip?.songID == skip.songID else { return }
                guard self.interruptionResumePolicy.playbackIsIntended,
                      self.currentSong?.id == skip.songID else {
                    self.cancelPendingSourceSkip()
                    return
                }
                remaining -= 1
                guard remaining > 0 else { break }
                self.pendingSourceSkip?.secondsRemaining = remaining
                if let current = self.pendingSourceSkip {
                    self.showPlaybackError(current.message, automaticallyDismiss: false)
                }
            }
            guard let self else { return }
            // 前进会重新起播,起播时会清倒计时;先放掉自己,免得把正在跑的这次前进一起取消。
            self.pendingSourceSkipTask = nil
            await self.completeSourceSkip(skip)
        }
    }

    /// 倒计时里点「立即跳过」。
    func skipUnavailableSourceNow() {
        guard let skip = pendingSourceSkip else { return }
        pendingSourceSkipTask?.cancel()
        pendingSourceSkipTask = nil
        Task { @MainActor [weak self] in await self?.completeSourceSkip(skip) }
    }

    /// 倒计时里点「取消」,或者期间暂停、换了歌:留在这首,只留原因。
    func cancelPendingSourceSkip() {
        guard let skip = pendingSourceSkip else { return }
        clearPendingSourceSkip()
        plog("✋ Source skip countdown cancelled for \(skip.sourceID.prefix(8))")
        if currentSong?.id == skip.songID {
            showPlaybackError(skip.reason, automaticallyDismiss: false)
        }
    }

    private func completeSourceSkip(_ skip: PendingSourceSkip) async {
        guard pendingSourceSkip?.songID == skip.songID, currentSong?.id == skip.songID else { return }
        pendingSourceSkip = nil
        acknowledgedSkippedSourceIDs.insert(skip.sourceID)
        await autoAdvanceAfterFailure(skippingSourceID: skip.sourceID, trigger: "unavailable-source-skip")
        if currentSong?.id == skip.songID, !isPlaying, !isLoading {
            // 前进没成(期间换了队列之类):至少把原因留在这首上。
            showPlaybackError(skip.reason, automaticallyDismiss: false)
        }
    }

    /// 跳过这个来源没缓存的歌之后,队列里还有没有能接着播的。
    private func hasPlayableSuccessor(skippingSourceID sourceID: String) -> Bool {
        upcomingQueueTraversalTargets(maximumCount: queueEntries.count).contains { target in
            let song = queueEntries[target.queueIndex].song
            return !SourceFailureAdvancePolicy.shouldSkipCandidate(
                failedSourceID: sourceID,
                candidateSourceID: song.sourceID
            ) || sourceManager?.hasUsableCachedAudioForPlayback(song) == true
        }
    }

    func dismissPlaybackError() {
        beginPlaybackErrorScope()
    }

    func suspendPlaybackAfterFailure(reason: String, message: String) {
        suspendPlaybackPreservingSelection(reason: reason)
        showPlaybackError(message, automaticallyDismiss: false)
    }

    /// - Parameter stallSourceID: For a stream read from this source, time out
    ///   only after the source has delivered nothing for `timeoutSeconds`. A
    ///   slow connection that keeps sending is still starting playback, and
    ///   giving up on it for a complete download only restarts the wait.
    func awaitFirstBuffer(
        from iteratorBox: BufferIteratorBox,
        timeoutSeconds: Int,
        stallSourceID: String? = nil
    ) async throws -> AVAudioPCMBuffer? {
        let box: PCMBufferBox = try await withThrowingTaskGroup(of: PCMBufferBox.self) { group in
            group.addTask {
                let buffer = try await iteratorBox.next()
                return PCMBufferBox(value: buffer)
            }
            group.addTask {
                guard let stallSourceID else {
                    do {
                        try await Task.sleep(for: .seconds(timeoutSeconds))
                    } catch {
                        return PCMBufferBox(value: nil)
                    }
                    throw CancellationError()
                }
                let startedAt = ProcessInfo.processInfo.systemUptime
                while true {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        return PCMBufferBox(value: nil)
                    }
                    // Offline for a few seconds: nothing will arrive, so end the
                    // wait now and let the caller say why.
                    if CloudPlaybackSource.remoteReadFailure(
                        sourceID: stallSourceID,
                        since: startedAt,
                        minimumOfflineDuration: RemoteReadFailurePolicy.sustainedOfflineInterval
                    ) == .noConnection {
                        throw CancellationError()
                    }
                    if SeekFirstBufferStallPolicy.hasStalled(
                        startedAt: startedAt,
                        lastTransferAt: CloudPlaybackSource.lastTransferUptime(sourceID: stallSourceID),
                        now: ProcessInfo.processInfo.systemUptime,
                        timeout: TimeInterval(timeoutSeconds)
                    ) {
                        throw CancellationError()
                    }
                }
            }
            let first = try await group.next() ?? PCMBufferBox(value: nil)
            group.cancelAll()
            return first
        }
        return box.value
    }

    /// A start whose stream could not reach its source, or got audio too
    /// slowly to begin. A complete download needs the same network, and moving
    /// on to the next item would only fail the same way (and, in a book, lose
    /// the chapter). Stop here and say which it was; Play tries this item again.
    private func stopStartForRemoteFailure(song: Song, failure: RemoteReadFailure) {
        switch failure {
        case .noConnection:
            plog("⚠️ '\(song.title)' could not reach its source; stopping instead of a complete-download fallback")
        case .tooSlow:
            plog("⚠️ '\(song.title)' source too slow to start; stopping instead of a complete-download fallback")
        }
        isLoading = false
        isPlaying = false
        showPlaybackError(Self.remoteFailureMessage(failure))
        republishNowPlayingSurfaces()
    }

    private func isNetworkTimeout(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorTimedOut {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNetworkTimeout(underlying)
        }
        return false
    }

    // MARK: - Playback Control

    func setPlaybackVolume(_ value: Float, persist: Bool = true) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        // 这是应用自己的音量：只缩放 Primuse 送出去的声音，不去碰系统音量，
        // 也就不会把别的 app 一起调小。
        audioEngine.setVolume(clamped, persist: persist)
        radioPlaybackController.setVolume(clamped)
        activeSystemMediaPlayer?.volume = clamped
        pushVolumeToCastingRenderer(clamped)
    }

    /// 投屏时声音是在远端设备上出的，本地的应用增益和输出设备硬件音量都够不着
    /// 它 —— 音量得走 UPnP RenderingControl 的 SetVolume 发过去。
    ///
    /// 拖动过程中每个鼠标事件都会写一次音量，而 SetVolume 是一次 SOAP 往返，
    /// 全发出去会把渲染器打满，所以停手 0.25 秒后只提交最后那一个值。渲染器
    /// 没有 RenderingControl 服务时调用会抛错，忽略即可 —— 那台设备本来就只
    /// 能在它自己那边调音量。
    private func pushVolumeToCastingRenderer(_ value: Float) {
        guard let controller = castingController else { return }
        let percent = Int((value * 100).rounded())
        castingVolumePushTask?.cancel()
        castingVolumePushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            try? await controller.setVolume(percent)
            self?.castingVolumePushTask = nil
        }
    }

    func play(song: Song, caller: String = #fileID, callerLine: Int = #line) async {
        // The listener's playback range, if one is on for this song.
        let song = songApplyingPlaybackRange(song)
        guard isSourceEnabledForPlayback(song.sourceID) else {
            plog("⛔ Playback ignored for disabled source id=\(song.sourceID.prefix(8))… song=\(song.id.prefix(8))…")
            showPlaybackError(String(localized: "playback_error_source_disabled"))
            return
        }
        prepareRecentMusicQueueForDirectPlayback(song)
        // The song after the previous one may already be open, decoded up to
        // its first seconds; this start then only hands that audio to the
        // output. Whatever path leaves without using it releases it.
        retainReplayGainSnapshot(for: nil)
        var unusedPreparedStart = takePreparedStart(for: song)
        defer {
            if let unused = unusedPreparedStart {
                releasePreparedStart(unused, reason: "start did not use it")
            }
        }
        // Store where the outgoing item was left while its position is still
        // the one on the clock; by the time `currentSong` changes it is not.
        rememberSpokenWordPosition(force: true)
        preparePlaybackMetadataSelection(for: song)
        registerPlayIntent()
        if isLiveRadio {
            stopRadioTransport(clearSelection: true)
        }
        playbackKind = .track
        // Invalidate any pending operations immediately
        if pendingAppleMusicRestoredPosition?.songID != song.id {
            pendingAppleMusicRestoredPosition = nil
        }
        let id = UUID()
        playID = id
        playStartTimeline = (id, ProcessInfo.processInfo.systemUptime)
        // 换歌就丢掉上一首的取流计划。Apple Music / 音乐视频等分支在下面直接
        // return, 不会走到 playFromURL 那次按 URL 的赋值, 所以必须在这里清。
        activeTranscodePlan = .original
        // 拖动进度触发的整文件物化会一直下到底, 切歌 / 停止时必须一并取消,
        // 否则被放弃的传输继续占用带宽和缓存配额。Apple Music / 投屏分支在
        // 下面直接 return, 取消必须排在它们前面。
        // 重入说明: seek 任务自身会经「拖到曲尾自动续播」和「冷启动重播」
        // 回到这里, 那两个调用点都先把 seekTask 句柄摘成 nil, 所以这里永远
        // 不会取消正在执行本函数的那个任务。
        seekTask?.cancel()
        seekTask = nil
        let transportTicket = beginAutomaticAdvanceTransport(
            itemID: song.id,
            reason: "play-request"
        )
        // 退役是同步的 (只取消 control 并派生退役任务), 切到另一首时不必等上
        // 一首的整文件下载彻底收尾才发布 —— 那个等待留在唯一需要它的地方:
        // playWithStreamingDownload 安装新 session control 之前。
        // 唯一的例外是重新播放同一首: 退役任务的 finalizeStreamingSession 按
        // .partial 路径定位会话, 若不等它跑完, 它会把这一首刚建立的新流式
        // 会话当成自己的那个结束掉 (取消前台 Range 取数并释放缓存租约)。
        let deferredStreamingDownloadSongID = retireStreamingDownloadPreparation()
        if streamingDownloadRetirement?.songID == song.id {
            await awaitStreamingDownloadRetirement()
            guard playID == id else { return }
        }
        resetDecodedBufferHealth(resetRecoveryAttempts: true)
        beginPlaybackErrorScope()
        cancelCrossfadeAttempt()
        clearPendingPlaybackRecovery()
        prefetchTask?.cancel()
        prefetchTask = nil
        sourceManager?.cancelBackgroundAudioCaching(keeping: [song.id])
        let callerFile = (caller as NSString).lastPathComponent
        plog("▶️ play(song: \(song.title)) playID=\(id.uuidString.prefix(8)) FROM=\(callerFile):\(callerLine)")

        // "Stop at end of current track" is tied to the track that was
        // current when the user enabled it. If the user explicitly skips or
        // selects another song, cancel that stale lock. Natural completion is
        // handled before next() by handleTrackEnd / the gapless boundary.
        if let lockedID = sleepStopAfterSongID, lockedID != song.id {
            plog("🌙 Sleep-at-track-end cancelled by explicit track change")
            sleepStopAfterSongID = nil
        }

        // 切歌即取消上一首遗留的 MV 后台下载(保留 .partial 可续传),
        // 避免连续切歌积累多个全量下载并发抢带宽。
        sourceManager?.cancelMusicVideoDownloads(keeping: song)

        if AppleMusicPlaybackOwnershipPolicy.shouldAwaitCastingHandoff(
            isLocalPlayback: song.sourceID != AppleMusicLibraryService.systemSourceID,
            hasPendingHandoff: appleMusicCastingHandoffTask != nil
        ) {
            appleMusicPlaybackTask?.cancel()
            appleMusicPlaybackTask = nil
            appleMusicTimeoutTask?.cancel()
            appleMusicTimeoutTask = nil
            activeAppleMusicRequestID = nil
            stopAppleMusicMirror()
            AppServices.shared.appleMusic.stopAppleMusic()
            isPrimuseManagingAppleMusicQueue = false
            guard await awaitCastingHandoffForLocalPlayback(ownerID: id),
                  isPendingTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "play-after-casting-handoff",
                    expectedTicket: transportTicket
                  ) else {
                return
            }
        }

        // Apple Music 歌走系统侧 ApplicationMusicPlayer (DRM 流不能经
        // AVAudioEngine 解), 跨 player 切换 — 先停我们自己的播放器再让
        // AppleMusicService 接手, audio session 系统自动 hand-off。
        if song.sourceID == AppleMusicLibraryService.systemSourceID {
            guard isPendingTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "apple-music-handoff-start",
                expectedTicket: transportTicket
            ) else { return }
            stopMusicVideoPlayback(clearPlayer: true)
            if await playAppleMusicImportedFileIfAvailable(song, playID: id, transportTicket: transportTicket) {
                return
            }
            await playAppleMusicSong(song, playID: id, transportTicket: transportTicket)
            return
        }

        // Cast 模式 ── 走 RemoteRendererController 推到远端 renderer, 不动
        // 本地 audioEngine。next/previous 走到这里时同样路由。
        if castingController != nil {
            stopMusicVideoPlayback(clearPlayer: true)
            await castSong(song, expectedTicket: transportTicket)
            return
        }

        // 上一首是 Apple Music → 切到本地: 先停 mirror task 并让系统侧停掉,
        // 避免 mirror 继续把 currentSong 改回 Apple Music 那首。
        if isAppleMusicMode
            || activeAppleMusicRequestID != nil
            || AppServices.shared.appleMusic.activePlaybackRequestID != nil {
            appleMusicPlaybackTask?.cancel()
            appleMusicPlaybackTask = nil
            appleMusicTimeoutTask?.cancel()
            appleMusicTimeoutTask = nil
            activeAppleMusicRequestID = nil
            stopAppleMusicMirror()
            AppServices.shared.appleMusic.stopAppleMusic()
        }
        isPrimuseManagingAppleMusicQueue = false

        // 切到新歌前主动触发上一首的 streaming session finalize, 让它有机会
        // 把 .partial 转成 final (如果缺口在 50MB 自动补齐阈值内)。已被退役的
        // 那首由退役任务在下载与解码泵收尾后 finalize, 这里不能抢在前面。
        if StreamingDownloadRetirementPolicy.shouldFinalizePreviousSession(
            previousSongID: currentSong?.id,
            newSongID: song.id,
            retiredSongID: deferredStreamingDownloadSongID
        ), let prev = currentSong {
            sourceManager?.finalizeStreamingSession(for: prev)
        }

        // Stop current playback
        decodingTask?.cancel()
        decodingTask = nil
        cancelGaplessTasks()
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        stopTimeUpdater()
        stopMusicVideoPlayback(clearPlayer: true)

        stageTrackPlaybackStart(song)

        if isKaraokeSessionActive, embeddedKaraokeFile?.songID == song.id, !isCastingMode {
            activeDecoderKind = .native
            seek(to: song.appliedPlaybackRange?.start ?? 0, startPlaying: true, isRecovery: true)
            return
        }

        do {
            // 播客单集起播前现探音频文件的真实大小与最终地址,见 AudioPlayerService+Podcast。
            let song = await preparePodcastEpisodeForPlayback(song)
            // Traversal excludes known outages; directly selecting one of
            // those entries retries its source without rebuilding the queue.
            // A prepared start checked its source while the previous song
            // played.
            if unusedPreparedStart == nil,
               await sourceManager?.playbackSourceIsUnavailable(
                   for: song, retryKnownUnavailable: true
               ) == true {
                if let sourceManager, sourceManager.isSourceManuallyOffline(song.sourceID) {
                    let message = await sourceManager.playbackSourceUnreachableMessage(
                        sourceID: song.sourceID,
                        skippedSongs: false
                    )
                    throw SourceError.connectionFailed(message)
                }
                throw SourceError.connectionFailed(String(localized: "status_network_unavailable"))
            }
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "play-after-source-probe",
                expectedTicket: transportTicket
            ) else { return }
            logPlayStage("source-checked", playID: id)
            let musicVideoStartResult = await startMusicVideoPlaybackIfAvailable(for: song, playID: id)
            if case .started = musicVideoStartResult {
                sourceManager?.cancelBackgroundAudioCaching(keeping: [])
                return
            }
            if case .cancelled = musicVideoStartResult { return }
            if case .needsAudioFallback = musicVideoStartResult,
               song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song),
               SpokenWordStore.shared.isSpokenWord(song) {
                // 有声内容的视频这次放不了:先只放声音,继续播放时别每次都再去试画面。
                spokenWordVideoFailedSongID = song.id
            }
            logPlayStage("mv-checked", playID: id)

            let sourceStreamEpoch = CloudPlaybackSource.streamEpochTicket(
                sourceID: song.sourceID
            )
            await sourceManager?.settleBackgroundAudioCacheForPlayback(of: song)
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "play-after-cache-wait",
                expectedTicket: transportTicket
            ) else { return }
            logPlayStage("cache-settled", playID: id)
            let url: URL
            if let prepared = unusedPreparedStart {
                url = prepared.url
            } else {
                url = try await resolvedURL(for: song)
            }
            // Check if another play was initiated while downloading
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "play-after-url-resolution",
                expectedTicket: transportTicket
            ) else { return }
            logPlayStage("url-resolved", playID: id)
            if url.isFileURL, playbackMetadataSourceType?(song.sourceID) == .local {
                await sourceManager?.noteCloudBackedLocalSourceIfNeeded(song.sourceID, url: url)
            }
            if url.isFileURL, await UbiquitousPlaybackFile.needsDownload(url) {
                try await downloadFromICloudBeforePlayback(url: url, song: song, playID: id)
                guard isLocalTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "play-after-icloud-download",
                    expectedTicket: transportTicket
                ) else { return }
                logPlayStage("icloud-downloaded", playID: id)
            }
            let preparedHandoff = unusedPreparedStart
            unusedPreparedStart = nil
            await playFromURL(
                song: song,
                url: url,
                playID: id,
                sourceStreamEpoch: sourceStreamEpoch,
                // The preparation already read this song's container profile.
                bypassSystemMediaPlayback: preparedHandoff != nil,
                preparedStart: preparedHandoff
            )
            if case .needsAudioFallback = musicVideoStartResult {
                markMusicVideoAudioFallbackIfNeeded(playID: id)
            }
        } catch {
            let action = PlaybackPipelineFailurePolicy.action(
                requestIsCurrent: playID == id,
                error: error
            )
            switch action {
            case .discardStaleResult:
                return
            case .preserveCurrentItem:
                if let assetError = error as? AppleMusicLocalAssetError {
                    plog("Apple Music local playback rejected reason=\(assetError.rawValue)")
                    suspendPlaybackAfterFailure(
                        reason: "apple-music-local-asset-unavailable",
                        message: assetError.localizedDescription
                    )
                    return
                }
                plog("🛡️ Playback URL resolution cancelled; preserving current item '\(song.title)'")
                invalidateAutomaticAdvance(reason: "playback-resolution-cancelled")
                isLoading = false
                isPlaying = false
                hasPreparedLocalPlayback = false
                pendingRecoveryTime = currentTime
                needsPlaybackRecovery = currentTime > 0
                updateNowPlayingInfo()
                updatePlaybackState()
                return
            case .advanceAfterFailure:
                break
            }
            plog("Playback URL resolution error: \(error)")
            if case CloudDriveError.downloadQuotaExceeded = error {
                await handleUnavailableSourceFailure(song: song, reason: error.localizedDescription)
                return
            }
            if playbackMetadataSourceType?(song.sourceID) == .appleMusicLibrary {
                suspendPlaybackAfterFailure(
                    reason: "apple-music-local-resolution-failure",
                    message: error.localizedDescription
                )
                return
            }
            showPlaybackError(
                (error as? UbiquitousPlaybackFile.DownloadError)?.errorDescription
                    ?? String(localized: "playback_error_connection")
            )
            isLoading = false
            let sourceUnavailable = await isSourceWideResolutionFailure(error, sourceID: song.sourceID)
            guard playID == id else { return }
            if sourceUnavailable {
                plog("⏭️ Source-wide playback failure; skipping unavailable entries from source \(song.sourceID.prefix(8))")
                let outageIsKnown = sourceManager?.isSourceKnownUnavailableForPlayback(song.sourceID) == true
                await autoAdvanceAfterFailure(skippingSourceID: song.sourceID)
                if outageIsKnown { await announceSkippedUnreachableSource(song.sourceID) }
                return
            }
            await autoAdvanceAfterFailure()
        }
    }

    /// 系统音乐库里这首歌交给 MusicKit 播放。用户自己导入的文件由 Primuse 播放,
    /// 投屏时或这首的文件刚打不开过除外。
    func playsThroughMusicKit(_ song: Song) -> Bool {
        guard song.sourceID == AppleMusicLibraryService.systemSourceID else { return false }
        return castingController != nil
            || appleMusicImportedFileRejectedSongID == song.id
            || AppServices.shared.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song) == nil
    }

    /// 用户自己导入「音乐」资料库、不在云端也没有 DRM 的歌, 用 AVPlayer 直接播放文件。
    /// 交给 MusicKit 时声音出自系统播放服务, 系统录屏录不到。返回 false 时交给 MusicKit。
    private func playAppleMusicImportedFileIfAvailable(
        _ song: Song,
        playID id: UUID,
        transportTicket: PlaybackAdvanceTicket
    ) async -> Bool {
        guard castingController == nil,
              appleMusicImportedFileRejectedSongID != song.id,
              let url = await AppServices.shared.appleMusicLibrary.importedFilePlaybackURL(for: song) else {
            return false
        }
        guard isPendingTransportStartAuthorized(
            playID: id,
            itemID: song.id,
            trigger: "apple-music-imported-file-handoff",
            expectedTicket: transportTicket
        ) else { return true }
        if isAppleMusicMode
            || activeAppleMusicRequestID != nil
            || AppServices.shared.appleMusic.activePlaybackRequestID != nil {
            appleMusicPlaybackTask?.cancel()
            appleMusicPlaybackTask = nil
            appleMusicTimeoutTask?.cancel()
            appleMusicTimeoutTask = nil
            activeAppleMusicRequestID = nil
            stopAppleMusicMirror()
            AppServices.shared.appleMusic.stopAppleMusic()
        }
        isPrimuseManagingAppleMusicQueue = false
        decodingTask?.cancel(); decodingTask = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        stopTimeUpdater()
        appleMusicImportedFilePlaybackSongID = song.id
        stageTrackPlaybackStart(song)
        var openingPosition: TimeInterval?
        if let restored = pendingAppleMusicRestoredPosition, restored.songID == song.id {
            openingPosition = restored.time
            pendingAppleMusicRestoredPosition = nil
        }
        if await startSystemAudioPlaybackIfPreferred(
            for: song,
            url: url,
            playID: id,
            sourceStreamEpoch: 0,
            playsImportedLibraryFile: true,
            openingPosition: openingPosition
        ) {
            return true
        }
        guard playID == id else { return true }
        appleMusicImportedFilePlaybackSongID = nil
        if let openingPosition { pendingAppleMusicRestoredPosition = (song.id, openingPosition) }
        return false
    }

    /// 导入的文件打不开时这首改回 MusicKit 播放, 从刚才的位置接着放。
    private func handAppleMusicImportedFileToMusicKit(
        _ song: Song,
        playID id: UUID,
        resumeTime: TimeInterval,
        shouldResume: Bool,
        error: Error?
    ) async {
        plog(
            "Apple Music imported file unavailable; using MusicKit at "
                + "\(String(format: "%.2f", resumeTime))s: \(error?.localizedDescription ?? "-")"
        )
        stopMusicVideoPlayback(clearPlayer: true)
        appleMusicImportedFileRejectedSongID = song.id
        appleMusicImportedFilePlaybackSongID = nil
        if resumeTime > 0 { pendingAppleMusicRestoredPosition = (song.id, resumeTime) }
        currentTime = resumeTime
        isLoading = false
        isPlaying = false
        updateNowPlayingInfo()
        updatePlaybackState()
        guard shouldResume, playID == id, currentSong?.id == song.id else { return }
        await play(song: song, caller: "AppleMusicImportedFileFallback")
    }

    /// Apple Music 歌路由 — 把 Primuse 自家播放器停掉, 让 AppleMusicLibraryService
    /// 通过 ApplicationMusicPlayer 接手 DRM 流播放。currentSong **保留**为这首
    /// Apple Music 歌, 让 NowPlayingView / MiniPlayer 复用同一份实现; mirror
    /// task 会持续把 ApplicationMusicPlayer 的状态同步到 self 的字段。
    private func playAppleMusicSong(
        _ song: Song,
        playID id: UUID,
        transportTicket: PlaybackAdvanceTicket
    ) async {
        // 停 Primuse 自家 engine, audio session 让给 ApplicationMusicPlayer。
        decodingTask?.cancel(); decodingTask = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        stopTimeUpdater()
        stopMusicVideoPlayback(clearPlayer: true)
        appleMusicImportedFilePlaybackSongID = nil
        let appleMusic = AppServices.shared.appleMusic
        appleMusicPlaybackTask?.cancel()
        appleMusicPlaybackTask = nil
        appleMusicTimeoutTask?.cancel()
        appleMusicTimeoutTask = nil
        // Install the shared request generation before isLoading and before
        // the mirror's immediate first sync. This both clears retained state
        // and prevents any older lookup/preflight from publishing afterward.
        appleMusic.beginPlaybackRequest(id: id)
        activeAppleMusicRequestID = id
        beginPlaybackErrorScope()
        guard await prepareAppleMusicPlaybackHandoff(requestID: id),
              playID == id,
              activeAppleMusicRequestID == id,
              isPendingTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "apple-music-after-renderer-handoff",
                expectedTicket: transportTicket
              ) else {
            appleMusic.cancelPlaybackRequest(id)
            activeAppleMusicRequestID = nil
            return
        }
        currentSong = song
        currentTime = 0
        duration = song.duration
        isLoading = true
        isPlaying = false
        isAtTrackEnd = false
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()

        // Native CarPlay/lock-screen commands are handled by MusicKit itself.
        // It needs the actual compatible traversal, while Primuse keeps the
        // complete queue and maps native transitions back to its slot UUIDs.
        let selectedQueueEntryMatches = queueEntries.indices.contains(currentIndex)
            && (
                queueEntries[currentIndex].song.id == song.id
                    || queueEntries[currentIndex].song.filePath == song.filePath
            )
        isPrimuseManagingAppleMusicQueue = AppleMusicQueueOwnershipPolicy.shouldUsePrimuseQueue(
            selectedQueueEntryMatches: selectedQueueEntryMatches
        )
        if isPrimuseManagingAppleMusicQueue {
            appleMusic.prepareForPrimuseManagedQueue()
        } else {
            appleMusic.setAppleMusicShuffle(shuffleEnabled)
            appleMusic.setAppleMusicRepeat(repeatMode)
        }
        // Capture before starting the mirror: its immediate first sync may
        // still contain the previous MusicKit queue.
        let managedQueue = isPrimuseManagingAppleMusicQueue ? appleMusicQueueProjection() : nil
        let queueContext = queue.filter { playsThroughMusicKit($0) }
        startAppleMusicMirror(requestID: id)
        let appleMusicLibrary = AppServices.shared.appleMusicLibrary

        // 15s 兜底必须先注册。Apple Music user-library sync 在缺 entitlement
        // 或系统账户服务异常时可能卡住；如果把 timeout 放在 await 之后,
        // UI 会永远停在 isLoading=true。
        appleMusicTimeoutTask = Task { @MainActor [weak self, songID = song.id] in
            try? await Task.sleep(for: .seconds(15))
            guard let self,
                  self.currentSong?.id == songID,
                  self.activeAppleMusicRequestID == id,
                  PlaybackRequestGenerationPolicy.shouldApplyResult(
                    requestID: id,
                    activeRequestID: self.playID,
                    isCancelled: Task.isCancelled
                  ),
                  AppServices.shared.appleMusic.isPlaybackRequestActive(id) else { return }
            let am = AppServices.shared.appleMusic
            var timedOut = false
            switch am.playbackPhase(for: id) {
            case .started:
                self.isLoading = false
            case .failed(let playbackError):
                self.lastPlaybackError = playbackError
                self.isLoading = false
            case .pending:
                self.appleMusicPlaybackTask?.cancel()
                self.appleMusicPlaybackTask = nil
                let message = String(localized: "playback_error_apple_music_generic")
                plog("⚠️Apple Music playback request timed out before start")
                am.failPlaybackRequest(id, message: message)
                self.isLoading = false
                self.lastPlaybackError = message
                timedOut = true
            case nil:
                return
            }
            self.appleMusicTimeoutTask = nil
            self.updateNowPlayingInfo()
            self.updatePlaybackState()
            if timedOut {
                await self.skipAfterAppleMusicStartFailure(requestID: id, ticket: transportTicket)
            }
        }

        // 不阻塞 play(song:) 调用方。成功后 AppleMusicService 的 mirror 会把
        // nowPlaying / progress 同步回来；失败或卡住由上面的 timeout 收口。
        let playbackTask = Task { @MainActor [weak self] in
            if let managedQueue {
                await appleMusicLibrary.playManagedQueue(managedQueue, requestID: id)
            } else {
                await appleMusicLibrary.play(primuseSong: song, queueContext: queueContext, requestID: id)
            }
            guard let self,
                  self.activeAppleMusicRequestID == id,
                  self.playID == id else { return }
            self.appleMusicPlaybackTask = nil
            switch AppServices.shared.appleMusic.playbackPhase(for: id) {
            case .started:
                self.appleMusicStartFailureSkips.recordStart()
            case .failed:
                await self.skipAfterAppleMusicStartFailure(requestID: id, ticket: transportTicket)
                return
            case .pending, nil:
                break
            }
            self.synchronizeAppleMusicQueue()
        }
        appleMusicPlaybackTask = playbackTask
    }

    private func appleMusicQueueProjection() -> AppleMusicLibraryService.ManagedQueue? {
        guard queueEntries.indices.contains(currentIndex),
              queueEntries[currentIndex].song.id == currentSong?.id
                || queueEntries[currentIndex].song.filePath == currentSong?.filePath else { return nil }
        // 这首播完就停(睡眠定时、每首播完都停、停止点标在这首上):只交给 MusicKit 这一首。
        if sleepStopAfterSongID == currentSong?.id || currentTrackEndStop != nil {
            return .init(entries: [queueEntries[currentIndex]], startIndex: 0, repeatMode: .off)
        }
        let traversal = (usesManagedShuffleOrder ? shuffledIndices : Array(queueEntries.indices))
            .filter { queueEntries.indices.contains($0) && isSongAvailableForNewPlayback(queueEntries[$0].song) }
        var indices = PlaybackQueueSegmentPolicy.indices(traversal: traversal, currentIndex: currentIndex) {
            playsThroughMusicKit(queueEntries[$0].song)
        }
        guard let startIndex = indices.firstIndex(of: currentIndex) else { return nil }
        var nativeRepeat = repeatMode == .all && indices.count != traversal.count ? .off : repeatMode
        // 停止点标在后面某一条上:MusicKit 放到那一条为止,停下由曲终处理接手。
        if let stopEntryID = queueStopAfterEntryID,
           let stopPosition = indices[startIndex...].firstIndex(where: { queueEntries[$0].id == stopEntryID }) {
            indices = Array(indices[...stopPosition])
            nativeRepeat = .off
        }
        return .init(entries: indices.map { queueEntries[$0] }, startIndex: startIndex, repeatMode: nativeRepeat)
    }

    func synchronizeAppleMusicQueue() {
        appleMusicQueueUpdateTask?.cancel()
        appleMusicQueueUpdateTask = nil
        if isPrimuseManagingAppleMusicQueue, queueEntries.isEmpty {
            AppServices.shared.appleMusic.retainCurrentManagedQueueEntry()
            return
        }
        guard isPrimuseManagingAppleMusicQueue,
              let requestID = activeAppleMusicRequestID,
              AppServices.shared.appleMusic.playbackPhase(for: requestID) == .started else { return }
        guard let projection = appleMusicQueueProjection() else {
            AppServices.shared.appleMusic.retainCurrentManagedQueueEntry()
            return
        }
        appleMusicQueueUpdateTask = Task { @MainActor in
            await AppServices.shared.appleMusicLibrary.updateManagedQueue(projection, requestID: requestID)
        }
    }

    /// #94: Primuse 托管 Apple Music 队列时按下一首 / 上一首, 要去的那条正好是系统队列里
    /// 紧挨着的那条 —— 让系统播放器自己跳, 再按条目 ID 收养这次换歌(锁屏、车机上切歌走的就是
    /// 这条收养路)。以前每按一次都经 `play(song:)` 把整段队列(日志里 requested=649)重新交给
    /// MusicKit。返回 false 时调用方照旧 `play(song:)` 重装: 暂停着、下一首是本地歌、要开新一轮
    /// 随机、队列或随机顺序刚改过还没同步到系统、停止点只留了当前这一条。
    func skipManagedAppleMusicQueueNatively(
        to target: QueueTraversalTarget,
        direction: AppleMusicManagedSkipPolicy.Direction
    ) async -> Bool {
        let appleMusic = AppServices.shared.appleMusic
        guard isAppleMusicMode,
              isPrimuseManagingAppleMusicQueue,
              let requestID = activeAppleMusicRequestID,
              playID == requestID,
              appleMusic.playbackPhase(for: requestID) == .started,
              // 暂停时按切歌原来会接着放, 系统 skip 不一定会; 留给重装。
              isPlaying, appleMusic.isAppleMusicPlaying,
              // 系统那段开着单曲循环时 skip 是换歌还是重放这首说不准, 留给重装。
              repeatMode != .one,
              target.pendingShuffleRound == nil,
              queueEntries.indices.contains(currentIndex),
              queueEntries.indices.contains(target.queueIndex),
              target.queueIndex != currentIndex else { return false }
        let currentEntry = queueEntries[currentIndex]
        let targetEntry = queueEntries[target.queueIndex]
        // Primuse 这边现在要交给系统的那段里目标也得紧挨着当前; 系统里装着的那段由
        // AppleMusicService 再核对一遍。镜像还没收养系统自己换的歌时当前条对不上, 也交给重装。
        guard currentEntry.song.id == currentSong?.id,
              appleMusic.nowPlayingQueueEntryID == currentEntry.id,
              playsThroughMusicKit(targetEntry.song),
              let projection = appleMusicQueueProjection(),
              AppleMusicManagedSkipPolicy.canSkipNatively(
                entryIDs: projection.entries.map { Optional($0.id) },
                currentIndex: projection.startIndex,
                currentEntryID: currentEntry.id,
                targetEntryID: targetEntry.id,
                direction: direction
              ) else { return false }
        let startedAt = ProcessInfo.processInfo.systemUptime
        rememberSpokenWordPosition(force: true)
        invalidateInterruptionResumePreservingIntent()
        let skipped = await appleMusic.skipManagedQueueNatively(
            from: currentEntry.id,
            to: targetEntry.id,
            direction: direction,
            requestID: requestID
        )
        // 等系统跳的这段时间里别处已经换了歌、停了, 或者队列变了: 那边说了算, 不再拿这次按键时
        // 算好的位置去重装。镜像已经把目标那条收养成当前条时, 就当这次跳成了。
        guard activeAppleMusicRequestID == requestID, playID == requestID,
              queueEntries.indices.contains(currentIndex),
              queueEntries.indices.contains(target.queueIndex),
              queueEntries[target.queueIndex].id == targetEntry.id else {
            plog("Apple Music managed skip \(direction.rawValue) superseded while waiting; skipped=\(skipped)")
            return true
        }
        let landedOnTarget = queueEntries[currentIndex].id == targetEntry.id
        guard landedOnTarget || queueEntries[currentIndex].id == currentEntry.id else {
            plog("Apple Music managed skip \(direction.rawValue) superseded while waiting; skipped=\(skipped)")
            return true
        }
        guard skipped || landedOnTarget else {
            plog("Apple Music managed skip \(direction.rawValue) unavailable natively; rebuilding the queue")
            return false
        }
        // `play(song:)` 换歌时顺手做的几件事。
        preparePlaybackMetadataSelection(for: targetEntry.song)
        if pendingAppleMusicRestoredPosition?.songID != targetEntry.song.id {
            pendingAppleMusicRestoredPosition = nil
        }
        // 立刻收养, 连按时下一次从新位置数起, 不必等镜像任务被唤醒。
        mirrorAppleMusicState(sessionGeneration: appleMusicMirrorGeneration, requestID: requestID)
        if let lockedID = sleepStopAfterSongID, lockedID != targetEntry.song.id {
            plog("🌙 Sleep-at-track-end cancelled by explicit track change")
            sleepStopAfterSongID = nil
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        plog("Apple Music managed queue native skip \(direction.rawValue) index=\(currentIndex) adopted=\(currentSong?.id == targetEntry.song.id) took=\(elapsed)ms")
        return true
    }

    /// 启动 Apple Music 状态镜像 ── observation tracking 监听 appleMusic 的
     /// nowPlayingSong / isAppleMusicPlaying / currentPlaybackTime 等字段,
     /// 每次变化把值 mirror 到 self 的 currentSong / isPlaying / currentTime 等。
     /// 切回本地播放或 stop 时取消。
     private func startAppleMusicMirror(requestID: UUID) {
         appleMusicMirrorTask?.cancel()
         appleMusicMirrorGeneration &+= 1
         let generation = appleMusicMirrorGeneration
         let am = AppServices.shared.appleMusic
         guard am.isPlaybackRequestActive(requestID) else { return }
         appleMusicMirrorTask = Task { @MainActor [weak self] in
             while !Task.isCancelled {
                 await self?.awaitNextAppleMusicChange(am: am)
                 guard let self,
                       self.activeAppleMusicRequestID == requestID,
                       PlaybackRequestGenerationPolicy.shouldApplyResult(
                        requestID: requestID,
                        activeRequestID: self.playID,
                        isCancelled: Task.isCancelled
                       ),
                       am.isPlaybackRequestActive(requestID),
                       AppleMusicQueueMirrorPolicy.isActiveSession(
                        sessionGeneration: generation,
                        activeGeneration: self.appleMusicMirrorGeneration,
                        isCancelled: Task.isCancelled
                       ) else { return }
                 self.mirrorAppleMusicState(
                    sessionGeneration: generation,
                    requestID: requestID
                 )
             }
         }
         // 首次进 Apple Music 模式时主动 mirror 一次, 不用等下一个 polling tick。
         mirrorAppleMusicState(sessionGeneration: generation, requestID: requestID)
     }

     /// 注意必须 @MainActor 隔离 ── withObservationTracking 的 read 阶段
     /// 要跟它访问的 Observable 在同一 actor (这里是 appleMusic 即 @MainActor)。
     /// 之前写成 nonisolated + MainActor.assumeIsolated 在 Task 任意线程上
     /// 触发了 precondition trap → 启动 Apple Music 播放秒闪退 (见 PR / 日志)。
     private func awaitNextAppleMusicChange(am: AppleMusicService) async {
         await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
             withObservationTracking {
                 _ = am.nowPlayingSong?.id
                 _ = am.nowPlayingRawSongID
                 _ = am.nowPlayingQueueEntryID
                 _ = am.isAppleMusicPlaying
                 _ = am.currentPlaybackTime
                 _ = am.currentDuration
                 _ = am.queueSongs.count
                 _ = am.repeatModeMirror
                 _ = am.shuffleEnabledMirror
                 _ = am.lastPlaybackError
                 _ = am.playbackRequestState
             } onChange: {
                 cont.resume()
             }
         }
     }

     func stopAppleMusicMirror() {
         // Bump before cancellation. `stopAppleMusic()` immediately changes
         // observed values and may wake the old checked continuation before
         // its cancelled task has otherwise had a chance to exit.
         appleMusicMirrorGeneration &+= 1
         appleMusicQueueUpdateTask?.cancel()
         appleMusicQueueUpdateTask = nil
         appleMusicMirrorTask?.cancel()
         appleMusicMirrorTask = nil
     }

     private func mirrorAppleMusicState(
        sessionGeneration: UInt64,
        requestID: UUID
     ) {
         // 用 appleMusic.nowPlayingSong 而不是 self.isAppleMusicMode 做 guard ──
         // 初次从 catalog 路径切到 Apple Music 时 currentSong 可能还是旧的本地
         // 歌, 等 mirror 第一次写入新值之后 isAppleMusicMode 才变 true。
         let am = AppServices.shared.appleMusic
         guard activeAppleMusicRequestID == requestID,
               PlaybackRequestGenerationPolicy.shouldApplyResult(
                requestID: requestID,
                activeRequestID: playID,
                isCancelled: false
               ),
               am.isPlaybackRequestActive(requestID),
               AppleMusicQueueMirrorPolicy.isActiveSession(
                sessionGeneration: sessionGeneration,
                activeGeneration: appleMusicMirrorGeneration,
                isCancelled: false
               ) else { return }
         guard let phase = am.playbackPhase(for: requestID) else { return }
         let previousPlayingState = isPlaying
         let previousLoadingState = isLoading
         switch phase {
         case .pending:
             return
         case .failed(let playbackError):
             lastPlaybackError = playbackError
             isLoading = false
             isPlaying = false
             pendingAppleMusicRestoredPosition = nil
             updateNowPlayingInfo()
             updatePlaybackState()
             return
         case .started:
             lastPlaybackError = am.lastPlaybackError
             isLoading = false
             isPlaying = am.isAppleMusicPlaying
         }
         // 这一拍可能同时换了歌: 先记下运输状态变化, 等 currentSong /
         // currentTime / duration 都落定之后再发布一次完整快照。在这里就发
         // 会把上一首的标题、封面和时长写进系统「正在播放」。
         let transportStateChanged = previousPlayingState != isPlaying
             || previousLoadingState != isLoading
         guard let nps = am.nowPlayingSong else {
             if transportStateChanged {
                 updateNowPlayingInfo()
                 updatePlaybackState()
             }
             return
         }
         isMirroringFromAppleMusic = true
         defer { isMirroringFromAppleMusic = false }
         var didPublishNowPlayingSnapshot = false

         // Adopt only a known occurrence in this queue. A native segment must
         // never replace the canonical mixed queue or collapse duplicate songs.
         if isPrimuseManagingAppleMusicQueue,
            let entryID = am.nowPlayingQueueEntryID,
            let index = queueEntries.firstIndex(where: { $0.id == entryID }),
            index != currentIndex || queueEntries[index].song.id != currentSong?.id {
             let song = queueEntries[index].song
             currentIndex = index
             if usesManagedShuffleOrder, let position = shuffledIndices.firstIndex(of: index) {
                 shufflePosition = position
             }
             currentSong = song
             currentTime = am.currentPlaybackTime
             duration = am.currentDuration > 0 ? am.currentDuration : song.duration
             isAtTrackEnd = false
             _ = beginAutomaticAdvanceTransport(itemID: song.id, reason: "apple-music-native-transition")
             persistPlaybackSession()
             updateNowPlayingInfo()
             updateNowPlayingArtworkIfNeeded()
             updatePlaybackState()
             didPublishNowPlayingSnapshot = true
             synchronizeAppleMusicQueue()
             plog("Apple Music native transition adopted index=\(index) queueCount=\(queueEntries.count)")
         }
         // 托管标记为真, 但 MusicKit 当前 entry 查不到队列行。段落投影为空时
         // 起播会退回不带 entry 映射的队列(见 playAppleMusicSong), 此后系统
         // 自己换的歌上面那段收养不了, 下面的原生分支又被托管标记挡住 ——
         // currentSong 就停在上一首, 而声音已经换了。这种时候按歌曲身份收养。
         let managedEntryIsMapped = am.nowPlayingQueueEntryID
             .map { entryID in queueEntries.contains { $0.id == entryID } } ?? false
         let managedQueueLostEntryMapping = isPrimuseManagingAppleMusicQueue && !managedEntryIsMapped
         if managedQueueLostEntryMapping {
             if !didLogUnmappedAppleMusicEntry {
                 didLogUnmappedAppleMusicEntry = true
                 plog(
                     "⚠️ Apple Music managed entry unmapped "
                         + "entry=\(am.nowPlayingQueueEntryID?.uuidString.prefix(8) ?? "nil") "
                         + "queueCount=\(queueEntries.count) index=\(currentIndex)"
                 )
             }
         } else {
             didLogUnmappedAppleMusicEntry = false
         }
         let pSong = AppServices.shared.appleMusicLibrary.canonicalPrimuseSong(for: nps)
         if let rawSongID = am.nowPlayingRawSongID, rawSongID != pSong.id {
             let aliasKey = "\(rawSongID)→\(pSong.id)"
             if rescuedAppleMusicLyricsAliases.insert(aliasKey).inserted {
                 Task {
                     await MetadataAssetStore.shared.preserveLyricsAlias(
                         fromSongID: rawSongID,
                         toSongID: pSong.id
                     )
                 }
             }
         }
         var didAdoptNativeSong = false
         if !isPrimuseManagingAppleMusicQueue || managedQueueLostEntryMapping,
            pSong.id != currentSong?.id {
             currentSong = pSong
             isAtTrackEnd = false
             didAdoptNativeSong = true
             // 失去映射的托管队列仍是 Primuse 自己的队列: 这首歌在队列里只
             // 出现一次时把索引对齐, 「下一首」和播放队列才不会停在旧位置。
             // 有重复出现就只换显示, 不猜是哪一次 —— 猜错会改掉遍历顺序。
             if managedQueueLostEntryMapping,
                queueEntries.indices.contains(currentIndex),
                queueEntries[currentIndex].song.id != pSong.id {
                 let occurrences = queueEntries.indices.filter {
                     queueEntries[$0].song.id == pSong.id
                 }
                 // 这里只对齐显示与索引, 不记播放次数: 规范化 id 在前几拍可能
                 // 从 catalog 版跳到资料库版, 那不是换歌, 记了会让统计虚高。
                 // 播放记录统一在 recordAppleMusicListening 里按这次播放的身份记。
                 if occurrences.count == 1 {
                     currentIndex = occurrences[0]
                     if usesManagedShuffleOrder,
                        let position = shuffledIndices.firstIndex(of: occurrences[0]) {
                         shufflePosition = position
                     }
                 }
             }
         }
         isPlaying = am.isAppleMusicPlaying
         if isPlaying, needsPlaybackRecovery {
             clearPendingPlaybackRecovery()
         }
         // 首次播 (isLoading=true) 收到 playing 状态才清 isLoading,
         // 避免 polling 命中前 UI 一直显示 spinner。
         currentTime = am.currentPlaybackTime
         if am.currentDuration > 0 { duration = am.currentDuration }
         if let restored = pendingAppleMusicRestoredPosition,
            restored.songID == pSong.id {
             am.seekAppleMusic(to: restored.time)
             currentTime = restored.time
             pendingAppleMusicRestoredPosition = nil
             clearPendingPlaybackRecovery()
         }
         recordAppleMusicListening(requestID: requestID)
         // MusicKit 自己换的歌只经过上面的镜像写入。不在这里补发的话, 锁屏 /
         // 灵动岛 / CarPlay 会一直停在上一首, 直到别的事件(暂停、歌词载入完)
         // 顺手发布一次 —— 表现就是系统侧显示与真正在放的那首对不上。
         if didAdoptNativeSong {
             updateNowPlayingInfo()
             updateNowPlayingArtworkIfNeeded()
             updatePlaybackState()
         } else if transportStateChanged, !didPublishNowPlayingSnapshot {
             updateNowPlayingInfo()
             updatePlaybackState()
         }
         // A MusicKit queue can only describe Apple Music entries. Mirroring
         // it over a mixed queue used to discard thousands of local songs as
         // soon as shuffle landed on one Apple Music track.
         // MusicKit briefly publishes an empty queue while stopping or while a
         // new queue is being installed. An empty transient snapshot must not
         // erase Primuse's canonical queue; explicit stop/clear paths already
         // clear it intentionally.
         if AppleMusicQueueMirrorPolicy.shouldApplySnapshot(
            sessionGeneration: sessionGeneration,
            activeGeneration: appleMusicMirrorGeneration,
            isCancelled: false,
            primuseOwnsCanonicalQueue: isPrimuseManagingAppleMusicQueue,
            snapshotCount: am.queueSongs.count
         ) {
             let newIDs = am.queueSongs.map(\.id)
             if newIDs != queueEntries.map(\.song.id) {
                 queueEntries = am.queueSongs.map { QueueEntry(song: $0) }
             }
             if let currentID = currentSong?.id,
                let mirroredIndex = queueEntries.firstIndex(where: { $0.song.id == currentID }) {
                 currentIndex = mirroredIndex
             }
             if repeatMode != am.repeatModeMirror { repeatMode = am.repeatModeMirror }
             if shuffleEnabled != am.shuffleEnabledMirror { shuffleEnabled = am.shuffleEnabledMirror }
         }
     }

     /// MusicKit 出声时自家播放时钟不走, 起播、系统自己换歌和收听进度都只
     /// 经过镜像。不在这里记的话, Apple Music 的歌既不会上报 Last.fm /
     /// ListenBrainz 和服务端, 也进不了听歌统计和最近播放 (#323)。收听秒数按
     /// MusicKit 播放时间的前进量算, 拖进度条跳过的部分不算, 和本地引擎一致。
     private func recordAppleMusicListening(requestID: UUID) {
         guard let song = currentSong else { return }
         let am = AppServices.shared.appleMusic
         let duration = am.currentDuration > 0 ? am.currentDuration : song.duration
         let step = AppleMusicListeningPolicy.advance(
            &appleMusicListening,
            occurrence: .init(
                requestID: requestID,
                queueEntryID: am.nowPlayingQueueEntryID,
                rawSongID: am.nowPlayingRawSongID,
                songID: song.id
            ),
            sample: .init(
                playbackTime: am.currentPlaybackTime,
                isPlaying: am.isAppleMusicPlaying,
                uptime: ProcessInfo.processInfo.systemUptime
            ),
            duration: duration
         )
         switch step {
         case .started:
             library?.recordPlayback(of: song.id)
             ScrobbleService.shared.handlePlaybackStarted(song: song)
             PlayHistoryStore.shared.beginSession(song: song)
         case .continued(let listened):
             ScrobbleService.shared.handleProgressTick(playedDelta: listened)
             PlayHistoryStore.shared.tick(playedDelta: listened)
         }
         // 资料库里的 Apple Music 歌可能没有时长, scrobble 会话开出来时就没有
         // 50% 阈值可比; MusicKit 报出时长后补给它。
         if song.duration <= 0, am.currentDuration > 0,
            let sessionSongID = appleMusicListening?.sessionSongID {
             ScrobbleService.shared.handlePlaybackDurationResolved(
                songID: sessionSongID,
                duration: am.currentDuration
             )
         }
     }

    /// At the end of a native segment, Primuse performs the next provider
    /// handoff or stops at the end of its canonical queue.
    func handleAppleMusicPlaybackEnded(requestID: UUID) {
        mirrorAppleMusicState(sessionGeneration: appleMusicMirrorGeneration, requestID: requestID)
        let appleMusic = AppServices.shared.appleMusic
        guard isPrimuseManagingAppleMusicQueue,
              isAppleMusicMode,
              activeAppleMusicRequestID == requestID,
              playID == requestID,
              interruptionResumePolicy.playbackIsIntended,
              appleMusic.isPlaybackRequestActive(requestID) else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.activeAppleMusicRequestID == requestID,
                  self.playID == requestID,
                  self.interruptionResumePolicy.playbackIsIntended,
                  AppServices.shared.appleMusic.isPlaybackRequestActive(requestID) else { return }
            await self.handleAppleMusicTrackEnd(requestID: requestID)
        }
    }

    func play(
        song: Song,
        from url: URL,
        bypassSystemMediaPlayback: Bool = false,
        shouldRecordPlaybackStart: Bool = true
    ) async {
        let song = songApplyingPlaybackRange(song)
        prepareRecentMusicQueueForDirectPlayback(song)
        retainReplayGainSnapshot(for: nil)
        registerPlayIntent()
        let sourceStreamEpoch = CloudPlaybackSource.streamEpochTicket(
            sourceID: song.sourceID
        )
        if isLiveRadio {
            stopRadioTransport(clearSelection: true)
        }
        playbackKind = .track
        // 与主 play(song:) 一致的路由: 投屏时推远端、Apple Music 镜像时先停镜像。
        // 否则本地 audioEngine 会与远端 renderer / 系统播放器同时出声, 且 mirror task
        // 仍会把 currentSong 改回 Apple Music 那首。
        let id = UUID()
        playID = id
        let transportTicket = beginAutomaticAdvanceTransport(
            itemID: song.id,
            reason: "direct-url-play-request"
        )
        resetDecodedBufferHealth(resetRecoveryAttempts: true)
        beginPlaybackErrorScope()
        cancelCrossfadeAttempt()
        clearPendingPlaybackRecovery()

        if AppleMusicPlaybackOwnershipPolicy.shouldAwaitCastingHandoff(
            isLocalPlayback: true,
            hasPendingHandoff: appleMusicCastingHandoffTask != nil
        ) {
            appleMusicPlaybackTask?.cancel()
            appleMusicPlaybackTask = nil
            appleMusicTimeoutTask?.cancel()
            appleMusicTimeoutTask = nil
            activeAppleMusicRequestID = nil
            stopAppleMusicMirror()
            AppServices.shared.appleMusic.stopAppleMusic()
            isPrimuseManagingAppleMusicQueue = false
            guard await awaitCastingHandoffForLocalPlayback(ownerID: id),
                  isPendingTransportStartAuthorized(
                    playID: id,
                    itemID: song.id,
                    trigger: "direct-url-after-casting-handoff",
                    expectedTicket: transportTicket
                  ) else {
                return
            }
        }

        if castingController != nil {
            await castSong(song, expectedTicket: transportTicket)
            return
        }
        if isAppleMusicMode
            || activeAppleMusicRequestID != nil
            || AppServices.shared.appleMusic.activePlaybackRequestID != nil {
            appleMusicPlaybackTask?.cancel()
            appleMusicPlaybackTask = nil
            appleMusicTimeoutTask?.cancel()
            appleMusicTimeoutTask = nil
            activeAppleMusicRequestID = nil
            stopAppleMusicMirror()
            AppServices.shared.appleMusic.stopAppleMusic()
        }
        isPrimuseManagingAppleMusicQueue = false
        decodingTask?.cancel()
        decodingTask = nil
        cancelGaplessTasks()
        audioEngine.stopPlayback()
        stopTimeUpdater()
        stopMusicVideoPlayback(clearPlayer: true)
        stageTrackPlaybackStart(song)
        await playFromURL(
            song: song,
            url: url,
            playID: id,
            sourceStreamEpoch: sourceStreamEpoch,
            bypassSystemMediaPlayback: bypassSystemMediaPlayback,
            shouldRecordPlaybackStart: shouldRecordPlaybackStart
        )
    }

    private func stageTrackPlaybackStart(_ song: Song) {
        isLoading = true
        isPlaying = false
        isAtTrackEnd = false
        currentSong = song
        if airPlaySampleBufferFallbackSongID != song.id { airPlaySampleBufferFallbackSongID = nil }
        duration = song.duration.sanitizedDuration
        currentTime = song.appliedPlaybackRange?.start ?? spokenWordOpeningPosition(for: song) ?? 0
        plog("▶️ currentSong set to: \(song.title)")
        // Publish the incoming track's clock before waiting for the first audio buffer.
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
    }

    private func playFromURL(
        song: Song,
        url: URL,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        formatRecoveryAttempt: Int = 0,
        forceDSDToPCM: Bool = false,
        bypassSystemMediaPlayback: Bool = false,
        shouldRecordPlaybackStart: Bool = true,
        preparedStart: PreparedPlaybackStart? = nil
    ) async {
        var pendingPreparedStart = preparedStart
        defer {
            if let unused = pendingPreparedStart {
                releasePreparedStart(unused, reason: "start did not use it")
            }
        }
        plog("▶️ playFromURL(song: \(song.title)) playID=\(id.uuidString.prefix(8))")
        plog("▶️   URL: \(redactedURL(url))")
        plog("▶️   scheme=\(url.scheme ?? "nil") isFileURL=\(url.isFileURL) ext=\(url.pathExtension) format=\(song.fileFormat) duration=\(song.duration)")
        // Chapter marks come from the file that is about to play, so a
        // streamed item simply has none until it has been cached locally.
        loadChaptersIfNeeded(for: song, fileURL: url.isFileURL ? url : nil)
        let isRemoteURL = url.scheme == "http" || url.scheme == "https"
        let isCloudStream = url.scheme == SourceManager.cloudStreamingScheme
        let requiresCurrentStreamEpoch = isRemoteURL || isCloudStream
        let streamEpochIsCurrent = !requiresCurrentStreamEpoch
            || CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: song.sourceID,
                ticket: sourceStreamEpoch
            )
        guard PlaybackURLRequestPolicy.canBegin(
            requestID: id,
            activeRequestID: playID,
            isCancelled: Task.isCancelled,
            requiresCurrentStreamEpoch: requiresCurrentStreamEpoch,
            streamEpochIsCurrent: streamEpochIsCurrent
        ) else {
            return
        }
        currentSong = song
        if airPlaySampleBufferFallbackSongID != song.id { airPlaySampleBufferFallbackSongID = nil }
        duration = song.duration.sanitizedDuration
        isLoading = true
        isPlaying = false
        hasPreparedLocalPlayback = false
        audioEngine.sampleTimeOffset = 0
        crossfadeTriggered = false; isCrossfading = false
        activeDecoderKind = .native
        // 本次播放的取流计划直接从已解析的 URL 反推 —— URL 就是那次决策的产物。
        // 之后这首歌的 seek / 断流恢复都复用它, 中途切换 Wi-Fi 与蜂窝不会让
        // 同一首歌换一条取流路径。换歌时这里会被重新赋值。
        activeTranscodePlan = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url)
        let isAdaptiveTranscodedStream = activeTranscodePlan.isTranscode
        var activeDSDMode: DSDPlaybackMode = .pcm

        if !bypassSystemMediaPlayback,
           await startSystemAudioPlaybackIfPreferred(
            for: song,
            url: url,
            playID: id,
            sourceStreamEpoch: sourceStreamEpoch
           ) {
            logPlayStage("system-player-started", playID: id)
            return
        }

        let remoteWAVProbeOutcome: RemoteWAVPlaybackPolicy.ProbeOutcome?
        if (isRemoteURL || isCloudStream), song.fileFormat == .wav, !isAdaptiveTranscodedStream {
            remoteWAVProbeOutcome = await probeRemoteWAVPayload(for: song, playbackURL: url)
        } else {
            remoteWAVProbeOutcome = nil
        }
        let remoteWAVRequiresCompleteFile = remoteWAVProbeOutcome.map {
            RemoteWAVPlaybackPolicy.requiresCompleteFile(
                persistedFormat: song.fileFormat,
                probeOutcome: $0
            )
        } ?? false

        let decoderAvailable: Bool
        if isRemoteURL || isCloudStream || nativeDecoder.canDecode(url: url) {
            decoderAvailable = true
        } else {
            decoderAvailable = await ffmpegCanDecodeOffMain(url)
        }
        guard playID == id else { return }
        guard decoderAvailable else {
            plog("Unsupported format: \(url.pathExtension)")
            isLoading = false
            await autoAdvanceAfterFailure()
            return
        }
        logPlayStage("decoder-checked", playID: id)

        do {
            activeDSDMode = try await configureOutputPipeline(
                for: song,
                url: url,
                expectedPlayID: id,
                forceDSDToPCM: forceDSDToPCM
            )
            guard playID == id else { return }
            logPlayStage("output-configured", playID: id)
            activeDSDPlaybackMode = activeDSDMode
            applySpatialAudioSettings()
            applyPlaybackRate()
            audioEffectsService.applySettings()
            equalizerService.applySettings()
            guard let outputFormat = audioEngine.outputFormat else {
                throw AudioDecoderError.decodingFailed("Audio engine not ready")
            }

            try startOutputEngine(dsdMode: activeDSDMode)

            // Reset volume immediately; apply ReplayGain asynchronously after playback starts
            audioEngine.resetPlayerVolume()

            if let prepared = pendingPreparedStart, !prepared.outputFormat.isEqual(outputFormat) {
                pendingPreparedStart = nil
                releasePreparedStart(
                    prepared,
                    reason: "output runs at sr\(outputFormat.sampleRate)/ch\(outputFormat.channelCount), prepared for sr\(prepared.outputFormat.sampleRate)/ch\(prepared.outputFormat.channelCount)"
                )
            }

            // Cloud streaming: instead of downloading the whole file, build
            // an SFBInputSource whose reads go through HTTP Range +
            // sparse-on-disk cache. SFBAudioEngine reads from it like any
            // file and we get instant playback.
            var completeRemoteWAVLocalURL: URL?
            if isCloudStream, remoteWAVRequiresCompleteFile,
               let manager = sourceManager {
                let completeURL = try await manager.resolveFullDownloadSourceURL(for: song)
                guard playID == id else { return }
                if completeURL.scheme == "http" || completeURL.scheme == "https" {
                    let probeDescription = remoteWAVProbeOutcome.map(String.init(describing:))
                        ?? "unavailable"
                    plog("▶️ Decoder: full-download WAV safety path (remote DTS probe: \(probeDescription))")
                    let cacheURL = playbackSettings.audioCacheEnabled ? manager.cacheURL(for: song) : nil
                    await playWithStreamingDownload(
                        song: song,
                        url: completeURL,
                        outputFormat: outputFormat,
                        playID: id,
                        cacheURL: cacheURL,
                        sourceStreamEpoch: sourceStreamEpoch,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                    return
                }
                completeRemoteWAVLocalURL = completeURL
            }

            let stream: AudioBufferStream
            /// Where in the file the decoder starts; nonzero for a CUE track,
            /// a medley slice or a range, whose stream is then trimmed
            /// relative to it.
            var decoderSourceStartTime: TimeInterval = 0
            // A CUE track or medley slice starts mid-file. Let the decoder
            // seek there, as a seek does, instead of decoding and discarding
            // everything before it — over a Range stream that is every track
            // before it fetched first.
            // 有声书、播客续播:解码器直接从记忆的位置开始,不先念出开头再跳过去。
            let spokenWordOpening = spokenWordOpeningPosition(for: song)
            let sliceStart = spokenWordOpening ?? decoderStartTime(for: song)
            if let prepared = pendingPreparedStart {
                pendingPreparedStart = nil
                plog("▶️ Decoder: prepared start (opened \(Int(prepared.age))s ago, kind=\(prepared.decoderKind)) outputFormat: sr\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                activeDecoderKind = prepared.decoderKind
                sourceManager?.resumeStandbyStreamingSession(for: song)
                logPlayStage("prepared-start", playID: id)
                stream = prepared.stream
            } else if isRemoteURL {
                if FileFormatRouter.requiresCompleteLocalFile(song.fileFormat)
                    || remoteWAVRequiresCompleteFile
                    || isAdaptiveTranscodedStream {
                    // 按网络转码的流与 WMA 转码流形状一致: 无 Content-Length、
                    // 不支持 Range。这条「整曲下载后解码」的链路今天就在承载
                    // 那种响应, 是唯一有生产运行证据的路径, 所以复用它。
                    let reason: String
                    if isAdaptiveTranscodedStream {
                        reason = "network-adaptive transcoded stream has no length or ranges"
                    } else if remoteWAVRequiresCompleteFile {
                        reason = "remote WAV content probe requires safe local routing"
                    } else {
                        reason = "custom formats require a local seekable stream"
                    }
                    plog("▶️ Decoder: full-download (\(reason))")
                    // 转码产物绝不写进原文件的持久缓存 —— 那会让一份 128kbps 的
                    // mp3 永久顶替用户的无损文件。它落到自己的临时目录里。
                    let cacheURL = isAdaptiveTranscodedStream
                        ? nil
                        : (playbackSettings.audioCacheEnabled ? sourceManager?.cacheURL(for: song) : nil)
                    await playWithStreamingDownload(
                        song: song,
                        url: url,
                        outputFormat: outputFormat,
                        playID: id,
                        cacheURL: cacheURL,
                        sourceStreamEpoch: sourceStreamEpoch,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart,
                        adaptiveTranscodePlan: activeTranscodePlan
                    )
                    return
                }
                if SourceManager.isTranscodedStreamURL(url), assetReaderDecoder.canDecode(url: url) {
                    // 服务端转码流(Subsonic WMA→mp3, 大小未知): 走 AVAssetReader 渐进
                    // 解码。不按 song.fileSize 做 HTTP Range(会读越界), 也不写按
                    // 大小校验的持久缓存。
                    plog("▶️ Decoder: AVAssetReader (reason: server transcoded stream, progressive, unknown length) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    await playWithFallbackDecoder(
                        song: song,
                        url: url,
                        outputFormat: outputFormat,
                        playID: id,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                    return
                }
                if let inputSource = await makeHTTPStreamingInputSource(
                    for: song,
                    url: url,
                    sourceStreamEpoch: sourceStreamEpoch
                ) {
                    logPlayStage("input-source-ready", playID: id)
                    plog("▶️ Decoder: HTTPRangePlaybackSource (reason: scheme=\(url.scheme ?? "?"), range-based HTTP streaming) cache=\(playbackSettings.audioCacheEnabled) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    activeDecoderKind = .httpStream
                    decoderSourceStartTime = sliceStart
                    stream = nativeDecoder.decode(
                        from: inputSource,
                        outputFormat: outputFormat,
                        startingAt: sliceStart > 0 ? sliceStart : nil,
                        onResolveSourceLength: makeResolveLengthCallback(for: song),
                        onDecoderOpened: offMainPlayStageLogger("decoder-opened", playID: id),
                        lengthCanWait: song.duration > 0
                    )
                } else if song.fileSize > 0 {
                    guard playID == id else { return }
                    plog("⚠️ HTTP range cache admission denied for known-size media; refusing unreserved full download")
                    showPlaybackError(String(localized: "offline_download_failed"))
                    isLoading = false
                    republishNowPlayingSurfaces()
                    return
                } else if isExternalURLItem(song), assetReaderDecoder.canDecode(url: url) {
                    // DLNA control points often push CGI/progressive URLs
                    // with no Content-Length. Full-download fallback waits
                    // for EOF before decoding, which leaves the sender stuck
                    // on loading. Let AVFoundation open the remote asset
                    // progressively before trying the legacy full download.
                    plog("▶️ Decoder: AVAssetReader (reason: \(isDLNACast(song) ? "DLNA" : "podcast") URL has no range/fileSize, progressive remote fallback) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    await playWithFallbackDecoder(
                        song: song,
                        url: url,
                        outputFormat: outputFormat,
                        playID: id,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                    return
                } else {
                    // Fallback for legacy rows / arbitrary URLs where fileSize is
                    // unknown. This preserves compatibility but still logs clearly
                    // that startup waits for a full download.
                    plog("▶️ Decoder: StreamingDownloadDecoder (reason: HTTP range unavailable or fileSize unknown, full-download fallback) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    let cacheURL = playbackSettings.audioCacheEnabled ? sourceManager?.cacheURL(for: song) : nil
                    await playWithStreamingDownload(
                        song: song,
                        url: url,
                        outputFormat: outputFormat,
                        playID: id,
                        cacheURL: cacheURL,
                        sourceStreamEpoch: sourceStreamEpoch,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                    return
                }
            } else if let completeRemoteWAVLocalURL {
                let shouldUseFFmpeg: Bool
                if remoteWAVProbeOutcome == .dts {
                    shouldUseFFmpeg = true
                } else {
                    shouldUseFFmpeg = await usesFFmpegDecoder(
                        for: song,
                        url: completeRemoteWAVLocalURL
                    )
                }
                decoderSourceStartTime = sliceStart
                if shouldUseFFmpeg {
                    activeDecoderKind = .ffmpeg
                    plog("▶️ Decoder: FFmpeg (reason: complete remote WAV safety path)")
                    stream = ffmpegDecoder.decode(
                        from: completeRemoteWAVLocalURL,
                        outputFormat: outputFormat,
                        startingAt: sliceStart > 0 ? sliceStart : nil,
                        onResolveSourceLength: makeResolveLengthCallback(for: song)
                    )
                } else {
                    plog("▶️ Decoder: NativeDecoder (reason: complete remote PCM WAV after unavailable prefix probe)")
                    stream = nativeDecoder.decode(
                        from: completeRemoteWAVLocalURL,
                        outputFormat: outputFormat,
                        startingAt: sliceStart > 0 ? sliceStart : nil,
                        onResolveSourceLength: makeResolveLengthCallback(for: song)
                    )
                }
            } else if isCloudStream, let manager = sourceManager {
                let inputSource: InputSource?
                do {
                    inputSource = try await manager.makeStreamingInputSource(
                        for: song,
                        cacheEnabled: playbackSettings.audioCacheEnabled,
                        expectedStreamEpoch: sourceStreamEpoch
                    )
                } catch is CancellationError {
                    guard playID == id else { return }
                    isLoading = false
                    return
                } catch let error as OfflineTransferValidationError {
                    guard playID == id else { return }
                    plog("⚠️ Cloud range cache admission failed: \(error.localizedDescription)")
                    showPlaybackError(String(localized: "offline_download_failed"))
                    isLoading = false
                    await autoAdvanceAfterFailure()
                    return
                } catch {
                    guard !Task.isCancelled, playID == id else { return }
                    if OperationCancellationPolicy.isCancellation(error) {
                        isLoading = false
                        return
                    }
                    plog("⚠️ Cloud range setup failed: \(error.localizedDescription)")
                    showPlaybackError(String(localized: "playback_error_connection"))
                    isLoading = false
                    let sourceUnavailable = await isSourceWideResolutionFailure(error, sourceID: song.sourceID)
                    guard playID == id else { return }
                    await autoAdvanceAfterFailure(skippingSourceID: sourceUnavailable ? song.sourceID : nil)
                    return
                }
                guard let inputSource else {
                    guard !Task.isCancelled, playID == id else { return }
                    isLoading = false
                    if CloudPlaybackSource.isStreamEpochTicketCurrent(
                        sourceID: song.sourceID, ticket: sourceStreamEpoch
                    ) {
                        await autoAdvanceAfterFailure()
                    }
                    return
                }
                // 解码器选型: 自定义 cloudStreamingScheme (primuse-stream://)
                // 走 CloudPlaybackSource。它包装一层 SFBInputSource, SFB read
                // 时按需走 HTTP Range fetch, 配合 sparse cache 实现"边下边播"。
                // 适合云盘 (Baidu / Aliyun / OneDrive / Dropbox) 的 dlink
                // 流式播放 ── 这些场景下不能像 NAS 那样直接给 SFBAudioEngine
                // 一个稳定的 HTTPS URL。
                logPlayStage("input-source-ready", playID: id)
                plog("▶️ Decoder: CloudPlaybackSource (reason: scheme=primuse-stream, range-based streaming) cache=\(playbackSettings.audioCacheEnabled) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                activeDecoderKind = .cloudStream
                decoderSourceStartTime = sliceStart
                stream = nativeDecoder.decode(
                    from: inputSource,
                    outputFormat: outputFormat,
                    startingAt: sliceStart > 0 ? sliceStart : nil,
                    onResolveSourceLength: makeResolveLengthCallback(for: song),
                    onDecoderOpened: offMainPlayStageLogger("decoder-opened", playID: id),
                    lengthCanWait: song.duration > 0
                )
            } else {
                let reason = "local file path (file:// scheme)"
                decoderSourceStartTime = sliceStart
                if await usesFFmpegDecoder(for: song, url: url) {
                    activeDecoderKind = .ffmpeg
                    plog("▶️ Decoder: FFmpeg (reason: \(reason)) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    stream = ffmpegDecoder.decode(
                        from: url,
                        outputFormat: outputFormat,
                        startingAt: decoderSourceStartTime > 0 ? decoderSourceStartTime : nil,
                        onResolveSourceLength: makeResolveLengthCallback(for: song)
                    )
                } else {
                    plog("▶️ Decoder: NativeDecoder (reason: \(reason)) outputFormat: sr=\(outputFormat.sampleRate) ch=\(outputFormat.channelCount)")
                    stream = nativeDecoder.decode(
                        from: url,
                        outputFormat: outputFormat,
                        dsdMode: activeDSDMode,
                        startingAt: decoderSourceStartTime > 0 ? decoderSourceStartTime : nil,
                        onResolveSourceLength: makeResolveLengthCallback(for: song)
                    )
                }
            }
            let playbackStream = smartSpeedProcessed(
                segmented(stream, for: song, sourceStartTime: decoderSourceStartTime),
                for: song
            )
            let iteratorBox = BufferIteratorBox(playbackStream.makeAsyncIterator())

            // Await first buffer — ensures we have audio data before calling play()
            // Wrapped in a 35s timeout race so a hung cloud fetch (revoked
            // dlink that never errors out, account-banned network stall)
            // doesn't leave the play button spinning forever. The
            // CloudPlaybackSource serve has its own 30s per-chunk timeout
            // — this one is the outer safety net.
            let firstBuffer: AVAudioPCMBuffer
            let firstBufferStartedAt = ProcessInfo.processInfo.systemUptime
            do {
                guard let buffer = try await awaitFirstBuffer(
                    from: iteratorBox,
                    timeoutSeconds: Self.firstBufferTimeoutSeconds,
                    stallSourceID: isCloudStream || isRemoteURL ? song.sourceID : nil
                ) else {
                    // Empty stream — skip to next
                    guard playID == id else { return }
                    isLoading = false
                    republishNowPlayingSurfaces()
                    await autoAdvanceAfterFailure()
                    return
                }
                guard playID == id else { return }
                firstBuffer = buffer
            } catch is CancellationError {
                guard !Task.isCancelled, playID == id else { return }
                if (isCloudStream || isRemoteURL),
                   let remoteFailure = remoteReadFailure(sourceID: song.sourceID, since: firstBufferStartedAt) {
                    stopStartForRemoteFailure(song: song, failure: remoteFailure)
                    return
                }
                // 云盘大文件逐 chunk 流式卡死(连接饥饿 / 冷文件 hydration)时,
                // 退回整文件渐进下载再试一次, 而不是直接报错跳过。
                if isCloudStream, await cloudFullDownloadFallback(
                    song: song,
                    outputFormat: outputFormat,
                    playID: id,
                    sourceStreamEpoch: sourceStreamEpoch,
                    shouldRecordPlaybackStart: shouldRecordPlaybackStart
                ) {
                    return
                }
                plog("⚠️ '\(song.title)' first-buffer timeout (35s) — likely cloud fetch stalled")
                showPlaybackError(String(localized: "playback_error_connection"))
                isLoading = false
                republishNowPlayingSurfaces()
                await autoAdvanceAfterFailure()
                return
            } catch {
                // Native decode failed on first buffer — try fallback decoder.
                // Cloud-stream URLs can't be opened by the FFmpeg fallback,
                // so let the caller surface the error instead.
                guard !Task.isCancelled, playID == id else { return }
                if SourceManager.isMissingFileError(error) {
                    showPlaybackError(SourceError.fileNotFound(song.title).localizedDescription)
                    isLoading = false
                    await autoAdvanceAfterFailure()
                    return
                }
                plog("⚠️ Native decode failed for '\(song.title)': \(error.localizedDescription)")
                if activeDecoderKind == .httpStream,
                   let remoteFailure = remoteReadFailure(sourceID: song.sourceID, since: firstBufferStartedAt) {
                    stopStartForRemoteFailure(song: song, failure: remoteFailure)
                } else if activeDecoderKind == .httpStream {
                    if isExternalURLItem(song), assetReaderDecoder.canDecode(url: url) {
                        plog("↳ HTTP range decode failed before first buffer; trying DLNA progressive AssetReader fallback")
                        await playWithFallbackDecoder(
                            song: song,
                            url: url,
                            outputFormat: outputFormat,
                            playID: id,
                            shouldRecordPlaybackStart: shouldRecordPlaybackStart
                        )
                    } else {
                        plog("↳ HTTP range decode failed before first buffer; falling back to full download")
                        guard await sourceManager?.cancelStreamingSessionForMaterialization(
                            for: song,
                            expectedStreamEpoch: sourceStreamEpoch
                        ) != false else { return }
                        let cacheURL = playbackSettings.audioCacheEnabled ? sourceManager?.cacheURL(for: song) : nil
                        await playWithStreamingDownload(
                            song: song,
                            url: url,
                            outputFormat: outputFormat,
                            playID: id,
                            cacheURL: cacheURL,
                            sourceStreamEpoch: sourceStreamEpoch,
                            shouldRecordPlaybackStart: shouldRecordPlaybackStart
                        )
                    }
                } else if !isCloudStream {
                    if activeDSDMode == .dop { throw error }
                    await playWithFallbackDecoder(
                        song: song,
                        url: url,
                        outputFormat: outputFormat,
                        playID: id,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                } else if let remoteFailure = remoteReadFailure(sourceID: song.sourceID, since: firstBufferStartedAt) {
                    stopStartForRemoteFailure(song: song, failure: remoteFailure)
                } else if let quotaMessage = CloudDownloadQuotaState.shared.exhaustedMessage(sourceID: song.sourceID) {
                    // 云盘这个月的下载流量用完了:整首下载一样会被拒,不再兜底,
                    // 直接说清原因,别让人以为是文件坏了。
                    plog("⛔️ '\(song.title)' not playable: cloud download quota exhausted")
                    await handleUnavailableSourceFailure(song: song, reason: quotaMessage)
                } else if await cloudFullDownloadFallback(
                    song: song,
                    outputFormat: outputFormat,
                    playID: id,
                    sourceStreamEpoch: sourceStreamEpoch,
                    shouldRecordPlaybackStart: shouldRecordPlaybackStart
                ) {
                    return
                } else {
                    isLoading = false
                    republishNowPlayingSurfaces()
                }
                return
            }
            guard !isRemoteURL && !isCloudStream
                    || CloudPlaybackSource.isStreamEpochTicketCurrent(
                        sourceID: song.sourceID,
                        ticket: sourceStreamEpoch
                    ) else {
                isLoading = false
                return
            }

            let bufferMatchesGraph = DirectPCMOutputSampleRatePolicy.bufferMatchesGraph(
                bufferSampleRate: firstBuffer.format.sampleRate,
                bufferChannelCount: firstBuffer.format.channelCount,
                graphSampleRate: outputFormat.sampleRate,
                graphChannelCount: outputFormat.channelCount
            )
            let actualHardwareRate = audioEngine.currentHardwareSampleRate
            let hardwareRateIsKnown = DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
                requestedSourceSampleRate: nil,
                actualHardwareSampleRate: actualHardwareRate
            ) != nil
            let graphMatchesHardware = audioEngine.outputMode != .highFidelity
                || !hardwareRateIsKnown
                || DirectPCMOutputSampleRatePolicy.hardwareMatches(
                    requestedSampleRate: outputFormat.sampleRate,
                    actualHardwareSampleRate: actualHardwareRate
                )
            if !bufferMatchesGraph || !graphMatchesHardware {
                plog(
                    "⚠️ PCM format changed before first schedule "
                        + "buffer=sr\(firstBuffer.format.sampleRate)/ch\(firstBuffer.format.channelCount) "
                        + "graph=sr\(outputFormat.sampleRate)/ch\(outputFormat.channelCount) "
                        + "hardware=sr\(actualHardwareRate); rebuilding once"
                )
                audioEngine.stopPlayback()
                guard formatRecoveryAttempt == 0 else {
                    throw AudioDecoderError.decodingFailed("PCM output format remained inconsistent after rebuild")
                }
                // Return first so the current AsyncStream iterator is released
                // and its decoder task is cancelled before the replacement
                // pipeline begins on the next MainActor turn.
                Task { @MainActor [weak self] in
                    guard let self,
                          PlaybackURLRequestPolicy.canBegin(
                            requestID: id,
                            activeRequestID: self.playID,
                            isCancelled: Task.isCancelled,
                            requiresCurrentStreamEpoch: requiresCurrentStreamEpoch,
                            streamEpochIsCurrent: !requiresCurrentStreamEpoch
                                || CloudPlaybackSource.isStreamEpochTicketCurrent(
                                    sourceID: song.sourceID,
                                    ticket: sourceStreamEpoch
                                )
                          ) else {
                        return
                    }
                    await self.playFromURL(
                        song: song,
                        url: url,
                        playID: id,
                        sourceStreamEpoch: sourceStreamEpoch,
                        formatRecoveryAttempt: formatRecoveryAttempt + 1,
                        forceDSDToPCM: forceDSDToPCM,
                        bypassSystemMediaPlayback: bypassSystemMediaPlayback,
                        shouldRecordPlaybackStart: shouldRecordPlaybackStart
                    )
                }
                return
            }

            // Schedule first buffer BEFORE play — playerNode has data ready
            logPlayStage("first-buffer", playID: id)
            plog("▶️ Decoder firstBuffer: kind=\(activeDecoderKind) frames=\(firstBuffer.frameLength) format=sr\(firstBuffer.format.sampleRate)/ch\(firstBuffer.format.channelCount)")
            plog("▶️ Engine state: outputFormat=sr\(outputFormat.sampleRate)/ch\(outputFormat.channelCount) mainVol=\(audioEngine.volume)")
            plog("▶️ Engine diagnostics: \(audioEngine.diagnosticInfo())")
            let gate = DecodedBufferGate(
                maxBufferedDuration: activeDecodedAudioLookahead,
                maxBufferedBytes: Self.maxInFlightDecodedBytes,
                maxBufferCount: Self.maxInFlightDecodedBufferCount
            )
            await scheduleTrackedDecodedBuffer(firstBuffer, gate: gate)
            guard !Task.isCancelled, playID == id else {
                await gate.drain()
                return
            }
            installDecodedBufferGate(gate, playID: id)
            hasPreparedLocalPlayback = true
            adaptiveTranscodeFallbackPlayID = nil
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "decoded-first-buffer"
            ) else {
                audioEngine.stopPlayback()
                hasPreparedLocalPlayback = false
                isLoading = false
                isPlaying = false
                needsPlaybackRecovery = currentSong?.id == song.id && !isAtTrackEnd
                pendingRecoveryTime = currentTime
                await gate.drain()
                republishNowPlayingSurfaces()
                return
            }
            // 有声内容从记忆位置直接起播时,时钟也从那里读。
            audioEngine.timelineOrigin = song.appliedPlaybackRange?.start ?? spokenWordOpening ?? 0
            let initialProgramVolume = await targetProgramVolume(for: song, url: url, allowFileRead: url.isFileURL)
            guard !Task.isCancelled, playID == id else { await gate.drain(); return }
            audioEngine.applyProgramVolume(initialProgramVolume)
            let didStartPlayback = audioEngine.play()
            if !didStartPlayback, activeDSDMode == .dop {
                await gate.drain()
                throw AudioDecoderError.decodingFailed("DoP player node failed to start")
            }
            logPlayStage("playing", playID: id)
            plog("▶️ After play(): \(audioEngine.diagnosticInfo())")

            // Fetch duration asynchronously if not already known.
            // Skip for cloud-stream URLs — fileInfo opens via SFBAudioEngine
            // by URL, which doesn't understand the custom scheme. Duration
            // for cloud songs is filled in by MetadataBackfillService.
            if duration <= 0, !song.isCueTrack, !isCloudStream, activeDecoderKind != .httpStream {
                Task {
                    let decoder: any PrimuseAudioDecoder = self.activeDecoderKind == .ffmpeg
                        ? self.ffmpegDecoder : self.nativeDecoder
                    if let info = try? await decoder.fileInfo(for: url) {
                        guard self.playID == id else { return }
                        self.duration = info.duration.sanitizedDuration
                        self.updateNowPlayingInfo()
                    }
                }
            }

            // Publish playing only after the underlying engine and player node
            // both confirm startup. A swallowed engine.start() error otherwise
            // leaves Control Center showing Pause while no audio exists.
            isPlaying = didStartPlayback
            isLoading = false
            if didStartPlayback {
                clearPendingPlaybackRecovery()
                if shouldRecordPlaybackStart {
                    library?.recordPlayback(of: song.id)
                    ScrobbleService.shared.handlePlaybackStarted(song: song)
                    PlayHistoryStore.shared.beginSession(song: song)
                }
                startTimeUpdater()
            } else {
                showPlaybackError(String(localized: "playback_error_decode"))
                stopTimeUpdater()
            }
            updateNowPlayingInfo()
            updateNowPlayingArtworkIfNeeded()
            updatePlaybackState()

            // Background-cache file for offline playback (if enabled).
            // Cloud streaming already writes to the same cache file as
            // it goes — duplicating via cacheInBackground would just
            // race two writers on the same path.
            if playbackSettings.audioCacheEnabled, !isCloudStream, activeDecoderKind != .httpStream, !isExternalURLItem(song) {
                sourceManager?.cacheInBackground(song: song, cacheEnabled: playbackSettings.audioCacheEnabled)
            }

            // Prefetch next song
            prefetchNextSong()

            // Decode remaining buffers in background task (hold-last for completion callback)
            decodingTask = Task { [id, iteratorBox, gate] in
                var lastBuffer: AVAudioPCMBuffer?
                var midStreamError = false
                defer { Task { await gate.drain() } }

                // 稳态解码泵整体移出 MainActor: 循环本身不再读主 actor 状态, 归属改由
                // pumpLease 逐块回答; 收尾逻辑仍留在外层这个主 actor Task 里。
                let loop = DecodedBufferSchedulingLoop<AVAudioPCMBuffer, UUID>(
                    playID: id,
                    lease: self.pumpLease,
                    gate: gate,
                    measure: { buffer in
                        DecodedBufferMeasurement(
                            duration: Self.decodedBufferDuration(buffer),
                            byteCount: Self.decodedBufferByteCount(buffer)
                        )
                    },
                    schedule: { [audioEngine = self.audioEngine] buffer, release in
                        audioEngine.scheduleDecodedBuffer(
                            buffer, on: .primary, completionCallbackType: .dataPlayedBack
                        ) { _ in release() }
                    }
                )
                let loopTask = Task.detached(priority: .userInitiated) {
                    await loop.run(next: { try await iteratorBox.next() })
                }
                let outcome = await withTaskCancellationHandler {
                    await loopTask.value
                } onCancel: {
                    loopTask.cancel()
                }

                switch outcome {
                case .cancelled, .lostOwnership:
                    return
                case .completed(let buffer, _):
                    lastBuffer = buffer
                case .failed(let error, let buffer, let scheduledCount):
                    lastBuffer = buffer
                    guard !Task.isCancelled, self.playID == id else { return }
                    if SourceManager.isMissingFileError(error) {
                        self.showPlaybackError(SourceError.fileNotFound(song.title).localizedDescription)
                        await self.autoAdvanceAfterFailure()
                        return
                    }
                    midStreamError = true
                    plog("⚠️ Decode error mid-stream for '\(song.title)' (scheduled \(scheduledCount) buffers): \(error.localizedDescription)")
                    let quotaMessage = self.activeDecoderKind == .cloudStream
                        ? CloudDownloadQuotaState.shared.exhaustedMessage(sourceID: song.sourceID) : nil
                    if quotaMessage == nil, self.playbackSettings.audioCacheEnabled,
                       self.activeDecoderKind == .cloudStream || self.activeDecoderKind == .httpStream {
                        self.beginRemoteMidStreamRecovery(song: song, playID: id)
                        return
                    }
                    self.showPlaybackError(quotaMessage ?? String(localized: "playback_error_decode"))
                    if scheduledCount < 3 {
                        if let quotaMessage {
                            await self.handleUnavailableSourceFailure(song: song, reason: quotaMessage)
                            return
                        }
                        // Too little decoded to be worth playing — bail now.
                        // Helper handles repeat-one (stop, don't loop broken
                        // file), shuffle correctness, and stop-when-no-next.
                        await self.autoAdvanceAfterFailure()
                        return
                    }
                }

                if !midStreamError, let finalBuffer = lastBuffer, !Task.isCancelled {
                    if self.scheduleOutgoingCrossfadeTailBuffer(finalBuffer, playID: id) { return }
                }
                guard !Task.isCancelled, self.playID == id else { return }
                if midStreamError {
                    // Cap the post-error grace period at `midStreamErrorGrace`.
                    // Without the cap, ~100 already-scheduled buffers would
                    // play out for ~20s before `autoAdvanceAfterFailure`
                    // fires (via the lastBuffer's `dataPlayedBack`
                    // completion). On CarPlay that looked like the player
                    // was frozen — no progress, no skip, until the buffer
                    // queue finally drained. Spawn a short timer Task that
                    // hard-cuts the audio engine and advances; whichever
                    // event happens first wins.
                    guard let failureTicket = self.playbackAdvancePolicy.activeTicket else { return }
                    Task { @MainActor [id, failureTicket] in
                        try? await Task.sleep(for: .seconds(Self.midStreamErrorGrace))
                        guard self.playID == id else { return }
                        let wasActive = self.isPlaying && self.audioEngine.isActuallyPlaying
                        guard self.automaticAdvanceDecision(
                            for: failureTicket,
                            trigger: "mid-stream-grace",
                            consume: false,
                            transportIsActive: wasActive
                        ) == .accepted else { return }
                        plog("🛑 mid-stream grace elapsed; stopping engine and advancing")
                        self.audioEngine.stopPlayback()
                        await self.autoAdvanceAfterFailure(
                            advanceTicket: failureTicket,
                            trigger: "mid-stream-grace",
                            transportIsActive: wasActive
                        )
                    }
                } else if let finalBuffer = lastBuffer {
                    // Natural EOF — schedule with track-end completion.
                    await self.scheduleDecodedFinalBuffer(finalBuffer, playID: id)
                }
            }
        } catch {
            guard !Task.isCancelled, playID == id else { return }
            if PlaybackPipelineFailurePolicy.action(
                requestIsCurrent: true,
                error: error
            ) == .preserveCurrentItem {
                plog("⏸️ Playback preparation unavailable; keeping '\(song.title)': \(error)")
                suspendPlaybackPreservingSelection(reason: "playback-preparation-unavailable", resumeTime: currentTime)
                if error is PlaybackAudioSessionFailure { showAudioOutputUnavailable() }
                return
            }
            plog("⚠️ Playback error for '\(song.title)': \(error.localizedDescription)")
            if activeDSDMode == .dop {
                audioEngine.stopPlayback()
                resetDecodedBufferHealth(resetRecoveryAttempts: false)
                await playFromURL(
                    song: song, url: url, playID: id, sourceStreamEpoch: sourceStreamEpoch,
                    formatRecoveryAttempt: formatRecoveryAttempt, forceDSDToPCM: true,
                    bypassSystemMediaPlayback: bypassSystemMediaPlayback,
                    shouldRecordPlaybackStart: shouldRecordPlaybackStart
                )
                return
            }
            showPlaybackError(String(localized: "playback_error_decode"))
            isLoading = false
            // Auto-skip on decode failure (or stop under repeat-one
            // instead of looping a broken file).
            await autoAdvanceAfterFailure()
        }
    }

    /// 云盘逐 chunk 流式失败(首缓冲超时 / serve 报错)时的兜底: 优先使用
    /// OneDrive 预授权直链渐进下载；WebDAV / NAS 等 connector 则通过统一的
    /// 完整文件缓存下载后重新打开，避免继续重复失败的 Range 请求。
    /// 返回 true 表示已接管(发起了下载或已切歌), 调用方不应再走默认错误分支。
    private func cloudFullDownloadFallback(
        song: Song,
        outputFormat: AVAudioFormat,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        shouldRecordPlaybackStart: Bool
    ) async -> Bool {
        guard let manager = sourceManager,
              let fallbackTicket = localPipelineAdvanceTicket else { return false }
        if let directURL = await manager.resolveDirectDownloadURL(for: song) {
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "cloud-direct-download-fallback",
                expectedTicket: fallbackTicket
            ) else { return true }
            plog("↳ cloud chunked-stream failed; falling back to full progressive download (\(song.fileSize / 1_048_576)MB) via \(directURL.host ?? "?")")
            guard await manager.cancelStreamingSessionForMaterialization(
                for: song,
                expectedStreamEpoch: sourceStreamEpoch
            ) else { return true }
            let cacheURL = playbackSettings.audioCacheEnabled ? manager.cacheURL(for: song) : nil
            await playWithStreamingDownload(
                song: song,
                url: directURL,
                outputFormat: outputFormat,
                playID: id,
                cacheURL: cacheURL,
                sourceStreamEpoch: sourceStreamEpoch,
                shouldRecordPlaybackStart: shouldRecordPlaybackStart
            )
            return true
        }

        guard isLocalTransportStartAuthorized(
            playID: id,
            itemID: song.id,
            trigger: "cloud-materialization-fallback",
            expectedTicket: fallbackTicket
        ) else { return true }

        guard playbackSettings.audioCacheEnabled else { return false }
        plog("↳ cloud chunked-stream failed; materializing a complete connector file")
        guard let cached = await materializeCachedURLForPlaybackRecovery(
            song,
            trigger: "cloud-materialization-fallback"
        ) else {
            return false
        }
        guard isLocalTransportStartAuthorized(
            playID: id,
            itemID: song.id,
            trigger: "cloud-materialized-fallback",
            expectedTicket: fallbackTicket
        ) else { return true }
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        stopTimeUpdater()
        cancelGaplessTasks()
        await playFromURL(
            song: song,
            url: cached,
            playID: id,
            sourceStreamEpoch: sourceStreamEpoch,
            bypassSystemMediaPlayback: true,
            shouldRecordPlaybackStart: shouldRecordPlaybackStart
        )
        return true
    }

    /// A connector-backed Range stream may fail after playback has already
    /// started. Materialize the same song once and resume from the audible
    /// position instead of converting a transient network timeout into a skip.
    /// This path is limited to enabled audio caching so it never persists a
    /// complete file behind the user's back when caching is disabled.
    func beginRemoteMidStreamRecovery(
        song: Song,
        playID id: UUID,
        frozenResumeTime: TimeInterval? = nil
    ) {
        guard sourceManager != nil, playID == id else { return }
        stopTimeUpdater()
        let resumeTime: TimeInterval
        if let frozenResumeTime {
            resumeTime = max(0, frozenResumeTime)
        } else {
            syncPlaybackProgressFromEngine()
            resumeTime = max(0, currentTime)
        }
        plog(String(
            format: "↳ remote Range stream failed at %.2fs; materializing complete file for one-shot recovery",
            resumeTime
        ))

        decodingTask?.cancel()
        decodingTask = nil
        resetDecodedBufferHealth(resetRecoveryAttempts: false)
        invalidateAutomaticAdvance(reason: "remote-mid-stream-recovery")
        let recoveryTicket = beginAutomaticAdvanceTransport(
            itemID: song.id,
            reason: "remote-recovery-pending"
        )
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        isPlaying = false
        isLoading = true
        updateNowPlayingInfo()
        updatePlaybackState()

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let cached = await self.materializeCachedURLForPlaybackRecovery(
                song,
                trigger: "remote-mid-stream-recovery"
            ) else {
                guard self.playID == id, self.currentSong?.id == song.id else { return }
                // 物化失败或停滞: 保留同位置的恢复票据, 网络恢复后用户按播放能从
                // 中断处继续, 而不是从头开始或"播放"一个空节点。
                self.pendingRecoveryTime = resumeTime
                self.needsPlaybackRecovery = true
                self.isLoading = false
                self.showPlaybackError(String(localized: "playback_error_connection"))
                await self.autoAdvanceAfterFailure(
                    advanceTicket: recoveryTicket,
                    trigger: "remote-recovery-failed",
                    transportIsActive: true
                )
                return
            }
            guard self.isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "remote-mid-stream-recovery-materialized",
                expectedTicket: recoveryTicket
            ) else {
                self.isLoading = false
                self.pendingRecoveryTime = resumeTime
                self.needsPlaybackRecovery = self.currentSong?.id == song.id
                self.republishNowPlayingSurfaces()
                return
            }

            self.activeDecoderKind = await self.usesFFmpegDecoder(for: song, url: cached)
                ? .ffmpeg
                : .native
            guard self.isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "remote-mid-stream-recovery-decoder",
                expectedTicket: recoveryTicket
            ) else {
                self.isLoading = false
                self.pendingRecoveryTime = resumeTime
                self.needsPlaybackRecovery = self.currentSong?.id == song.id
                self.republishNowPlayingSurfaces()
                return
            }
            plog("↳ remote playback recovered from complete local cache; resuming at \(String(format: "%.2f", resumeTime))s")
            self.seek(to: resumeTime, startPlaying: true, isRecovery: true)
        }
    }

    @discardableResult
    func retireStreamingDownloadPreparation(
        matchingID: UUID? = nil
    ) -> String? {
        guard let active = activeStreamingDownloadPreparation,
              matchingID == nil || active.id == matchingID else { return nil }
        activeStreamingDownloadPreparation = nil
        active.control.cancel()

        let retirementID = UUID()
        let preceding = streamingDownloadRetirement?.task
        let manager = sourceManager
        let task = Task { @MainActor [weak self] in
            if let preceding {
                await preceding.value
            }
            await active.control.waitForTermination()
            manager?.finalizeStreamingSession(for: active.song)
            guard let self,
                  self.streamingDownloadRetirement?.id == retirementID else { return }
            self.streamingDownloadRetirement = nil
        }
        streamingDownloadRetirement = StreamingDownloadRetirement(
            id: retirementID,
            songID: active.song.id,
            task: task
        )
        return active.song.id
    }

    private func awaitStreamingDownloadRetirement() async {
        while let retirement = streamingDownloadRetirement {
            await retirement.task.value
            if streamingDownloadRetirement?.id == retirement.id {
                streamingDownloadRetirement = nil
            }
        }
    }

    private func cancelAndAwaitStreamingDownloadPreparation(id: UUID) async {
        guard retireStreamingDownloadPreparation(matchingID: id) != nil else { return }
        await awaitStreamingDownloadRetirement()
    }

    private func completeStreamingDownloadPreparation(id: UUID) {
        guard activeStreamingDownloadPreparation?.id == id else { return }
        activeStreamingDownloadPreparation = nil
    }

    /// Full-download fallback for remote URLs whose length is unknown or
    /// whose server rejects Range reads. Handles self-signed HTTPS
    /// certificates that AVAssetReader cannot.
    /// - Parameter adaptiveTranscodePlan: 非 `.original` 时这条流是服务端按
    ///   网络策略转出来的 mp3。它的长度与 `song.fileSize` 无关, 落盘位置也不是
    ///   原文件的持久缓存, 解码器要按实际交付的 mp3 选而不是按 `song.fileFormat`。
    private func playWithStreamingDownload(
        song: Song, url: URL, outputFormat: AVAudioFormat,
        playID id: UUID, cacheURL: URL?, sourceStreamEpoch: UInt64,
        shouldRecordPlaybackStart: Bool = true,
        adaptiveTranscodePlan: SourceTranscodePlan = .original
    ) async {
        _ = retireStreamingDownloadPreparation()
        await awaitStreamingDownloadRetirement()
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: sourceStreamEpoch
        ), playID == id else { return }

        // 转码流的字节数与原文件毫无关系, 按码率×时长自己估一个配额;
        // 原始路径继续用 song.fileSize(传 nil 即可), 行为不变。
        let adaptiveTranscodeBitRate = adaptiveTranscodePlan.transcodedBitRateKbps
        let expectedTransferBytes = adaptiveTranscodeBitRate.map {
            AdaptiveStreamQualityPolicy.maximumTranscodedTransferBytes(
                bitRateKbps: $0,
                duration: song.duration
            )
        }
        guard let prepared = await sourceManager?.prepareHTTPStreamingCache(
            for: song,
            prefersPersistentCache: cacheURL != nil,
            expectedTransferBytes: expectedTransferBytes
        ) else {
            guard playID == id else { return }
            showPlaybackError(String(localized: "offline_download_failed"))
            isLoading = false
            return
        }
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: sourceStreamEpoch
        ) else {
            sourceManager?.finalizeStreamingSession(for: song)
            return
        }
        guard await sourceManager?.cancelStreamingSessionForMaterialization(
            for: song,
            expectedStreamEpoch: sourceStreamEpoch
        ) != false,
              self.playID == id,
              CloudPlaybackSource.isStreamEpochTicketCurrent(
                  sourceID: song.sourceID,
                  ticket: sourceStreamEpoch
              ) else {
            sourceManager?.finalizeStreamingSession(for: song)
            return
        }
        let streamURL = url
        // 用本次转码的容器选择解码器，不能沿用原文件的扩展名。
        let downloadFileExtension = adaptiveTranscodeBitRate == nil
            ? song.fileFormat.rawValue
            : (adaptiveTranscodePlan.transcodedFormat ?? .mp3).rawValue
        let completedFileProvider: (@Sendable () async throws -> URL)?
        let admittedCacheURL: URL?
        if let bitRateKbps = adaptiveTranscodeBitRate, let manager = sourceManager {
            let format = adaptiveTranscodePlan.transcodedFormat ?? .mp3
            let destination = manager.adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRateKbps, format: format)
            let transcodeFileName = destination.lastPathComponent
            switch ProgressiveTranscodeFormatPolicy.adaptiveDeliveryMode(
                hasCompletedFileOnDisk: FileManager.default.fileExists(atPath: destination.path),
                supportsProgressive: StreamingDownloadDecoder.decodesProgressively(
                    fileExtension: downloadFileExtension,
                    url: streamURL
                )
            ) {
            case .useCachedCompleteFile:
                completedFileProvider = { destination }
                admittedCacheURL = nil
            case .streamProgressively:
                manager.cancelAdaptiveTranscodeMaterialization(named: transcodeFileName)
                manager.pruneAdaptiveTranscodeCache(alsoKeeping: [transcodeFileName])
                completedFileProvider = nil
                admittedCacheURL = destination
            case .materializeCompleteFile:
                completedFileProvider = { [song] in
                    try await withTaskCancellationHandler {
                        guard let ready = await manager.materializeAdaptiveTranscode(
                            song: song,
                            bitRateKbps: bitRateKbps,
                            streamURL: streamURL,
                            sourceStreamEpoch: sourceStreamEpoch
                        ) else {
                            throw AudioDecoderError.decodingFailed("transcoded stream unavailable")
                        }
                        return ready
                    } onCancel: {
                        Task { @MainActor in
                            manager.cancelAdaptiveTranscodeMaterialization(named: transcodeFileName)
                        }
                    }
                }
                admittedCacheURL = nil
            }
        } else {
            completedFileProvider = nil
            admittedCacheURL = prepared.persistOnComplete ? prepared.url : nil
        }
        let admittedMaximumBytes = Int(clamping: prepared.maximumTransferBytes)
        let preparationID = UUID()
        let sessionControl = StreamingDownloadSessionControl()
        activeStreamingDownloadPreparation = ActiveStreamingDownloadPreparation(
            id: preparationID,
            song: song,
            control: sessionControl
        )
        let rawStream = streamingDecoder.decode(
            from: url,
            outputFormat: outputFormat,
            cacheFileURL: admittedCacheURL,
            fileExtension: downloadFileExtension,
            maximumDownloadBytes: admittedMaximumBytes,
            sourceID: song.sourceID,
            streamEpoch: sourceStreamEpoch,
            sessionControl: sessionControl,
            completedFileProvider: completedFileProvider,
            // 解不开的转码产物要就地删掉 —— 它是「存在即完整」, 留着会被
            // 后续每次播放反复命中。原文件缓存的既有保留语义不受影响。
            removesDestinationOnDecodeFailure: adaptiveTranscodeBitRate != nil,
            // 转码产物不是这首歌的权威来源, 不拿它回写库里的时长 ——
            // 策略本来就要求时长已知才允许转码。
            onResolveSourceLength: adaptiveTranscodeBitRate == nil
                ? makeResolveLengthCallback(for: song)
                : nil,
            // 长度未知的 MP3(群晖 Audio Station 整轨切出来的分轨等服务端现转的流)
            // 边下边解, 不等整首下完才出声。按网络转码的流仍走单飞物化。
            allowsProgressiveDecoding: completedFileProvider == nil,
            // CUE 分轨与串烧切片下载的是整份文件, 它的长度这里不知道。
            expectedDuration: song.cueStartTime == nil && song.cueEndTime == nil
                && song.withoutAppliedPlaybackRange.duration > 0
                ? song.withoutAppliedPlaybackRange.duration
                : nil
        )
        let stream = smartSpeedProcessed(segmented(rawStream, for: song), for: song)
        let iteratorBox = BufferIteratorBox(stream.makeAsyncIterator())
        let downloadStartedAt = ProcessInfo.processInfo.systemUptime

        do {
            // A server that transcodes on the fly can take minutes to send a
            // long track; the download reports its chunks, so give up only once
            // the source has sent nothing for the whole timeout.
            guard let firstBuffer = try await awaitFirstBuffer(
                from: iteratorBox,
                timeoutSeconds: Self.remoteFallbackFirstBufferTimeoutSeconds,
                stallSourceID: song.sourceID
            ) else {
                await cancelAndAwaitStreamingDownloadPreparation(id: preparationID)
                guard playID == id else { return }
                plog("⚠️ StreamingDownload: empty stream for '\(song.title)'")
                if await retryAdaptiveTranscodeAfterStartupFailure(
                    song: song, failedPlan: adaptiveTranscodePlan, playID: id,
                    sourceStreamEpoch: sourceStreamEpoch,
                    shouldRecordPlaybackStart: shouldRecordPlaybackStart
                ) { return }
                isLoading = false
                await autoAdvanceAfterFailure()
                return
            }
            guard playID == id else {
                await cancelAndAwaitStreamingDownloadPreparation(id: preparationID)
                return
            }
            completeStreamingDownloadPreparation(id: preparationID)

            plog("🌊 StreamingDownload firstBuffer: frames=\(firstBuffer.frameLength) sr=\(firstBuffer.format.sampleRate)")
            plog("🌊 Engine diagnostics before play: \(audioEngine.diagnosticInfo())")
            activeDecoderKind = .streaming
            let gate = DecodedBufferGate(
                maxBufferedDuration: activeDecodedAudioLookahead,
                maxBufferedBytes: Self.maxInFlightDecodedBytes,
                maxBufferCount: Self.maxInFlightDecodedBufferCount
            )
            await scheduleTrackedDecodedBuffer(firstBuffer, gate: gate)
            guard !Task.isCancelled, playID == id else {
                await gate.drain()
                return
            }
            installDecodedBufferGate(gate, playID: id)
            hasPreparedLocalPlayback = true
            adaptiveTranscodeFallbackPlayID = nil
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "full-download-first-buffer"
            ) else {
                audioEngine.stopPlayback()
                hasPreparedLocalPlayback = false
                isLoading = false
                isPlaying = false
                needsPlaybackRecovery = currentSong?.id == song.id && !isAtTrackEnd
                pendingRecoveryTime = currentTime
                await gate.drain()
                republishNowPlayingSurfaces()
                return
            }
            audioEngine.timelineOrigin = song.appliedPlaybackRange?.start ?? 0
            let initialProgramVolume = await targetProgramVolume(for: song, url: url, allowFileRead: url.isFileURL)
            guard !Task.isCancelled, playID == id else { await gate.drain(); return }
            audioEngine.applyProgramVolume(initialProgramVolume)
            let didStartPlayback = audioEngine.play()
            logPlayStage("playing (complete-file download)", playID: id)
            plog("🌊 Engine diagnostics after play: \(audioEngine.diagnosticInfo())")

            // Fetch duration asynchronously if needed。SFBAudioDecoder 只支持
            // file:// URL,远程 HTTP/HTTPS URL 走到这条路径会抛 NSException
            // (NSAssertionHandler) 整 app SIGABRT,`try?` 接不住 ObjC 异常。
            // 远程流的 duration 由 streamingDownloadDecoder 自己解出来,这里跳过。
            if duration <= 0 && !song.isCueTrack && url.isFileURL {
                Task {
                    let decoder: any PrimuseAudioDecoder = await self.usesFFmpegDecoder(for: song, url: url)
                        ? self.ffmpegDecoder : self.nativeDecoder
                    if let info = try? await decoder.fileInfo(for: url) {
                        guard self.playID == id else { return }
                        self.duration = info.duration.sanitizedDuration
                        self.updateNowPlayingInfo()
                    }
                }
            }

            isPlaying = didStartPlayback
            isLoading = false
            if didStartPlayback {
                clearPendingPlaybackRecovery()
                if shouldRecordPlaybackStart {
                    library?.recordPlayback(of: song.id)
                    ScrobbleService.shared.handlePlaybackStarted(song: song)
                    PlayHistoryStore.shared.beginSession(song: song)
                }
                startTimeUpdater()
            } else {
                showPlaybackError(String(localized: "playback_error_decode"))
                stopTimeUpdater()
            }
            updateNowPlayingInfo()
            updateNowPlayingArtworkIfNeeded()
            updatePlaybackState()

            // Prefetch next song while current one plays
            prefetchNextSong()

            // Decode remaining buffers
            decodingTask = Task { [id, iteratorBox, gate] in
                var lastBuffer: AVAudioPCMBuffer?
                defer { Task { await gate.drain() } }

                // 稳态解码泵整体移出 MainActor: 循环本身不再读主 actor 状态, 归属改由
                // pumpLease 逐块回答; 收尾逻辑仍留在外层这个主 actor Task 里。
                let loop = DecodedBufferSchedulingLoop<AVAudioPCMBuffer, UUID>(
                    playID: id,
                    lease: self.pumpLease,
                    gate: gate,
                    measure: { buffer in
                        DecodedBufferMeasurement(
                            duration: Self.decodedBufferDuration(buffer),
                            byteCount: Self.decodedBufferByteCount(buffer)
                        )
                    },
                    schedule: { [audioEngine = self.audioEngine] buffer, release in
                        audioEngine.scheduleDecodedBuffer(
                            buffer, on: .primary, completionCallbackType: .dataPlayedBack
                        ) { _ in release() }
                    }
                )
                let loopTask = Task.detached(priority: .userInitiated) {
                    await loop.run(next: { try await iteratorBox.next() })
                }
                let outcome = await withTaskCancellationHandler {
                    await loopTask.value
                } onCancel: {
                    loopTask.cancel()
                }

                switch outcome {
                case .cancelled, .lostOwnership:
                    return
                case .completed(let buffer, _):
                    lastBuffer = buffer
                case .failed(let error, let buffer, let scheduledCount):
                    lastBuffer = buffer
                    if !Task.isCancelled, self.playID == id {
                        plog("⚠️ StreamingDownload decode error (scheduled \(scheduledCount) buffers): \(error.localizedDescription)")
                        if scheduledCount < 3 {
                            self.showPlaybackError(String(localized: "playback_error_decode"))
                            // Helper handles stop()/next()/repeat-one
                            // semantics — don't pre-stop here, otherwise
                            // we'd race the next()-→play() restart.
                            await self.autoAdvanceAfterFailure()
                            return
                        }
                    }
                }

                if let finalBuffer = lastBuffer {
                    guard !Task.isCancelled else { return }
                    if self.scheduleOutgoingCrossfadeTailBuffer(finalBuffer, playID: id) { return }
                    guard self.playID == id else { return }
                    await self.scheduleDecodedFinalBuffer(finalBuffer, playID: id)
                }
            }
        } catch is CancellationError {
            await cancelAndAwaitStreamingDownloadPreparation(id: preparationID)
            guard !Task.isCancelled, playID == id else { return }
            plog("⚠️ StreamingDownload first-buffer timeout for '\(song.title)': source sent nothing for \(Self.remoteFallbackFirstBufferTimeoutSeconds)s")
            // Offline: a lower bit rate or the next item fails the same way.
            if let failure = remoteReadFailure(sourceID: song.sourceID, since: downloadStartedAt),
               failure == .noConnection {
                stopStartForRemoteFailure(song: song, failure: failure)
                return
            }
            if await retryAdaptiveTranscodeAfterStartupFailure(
                song: song, failedPlan: adaptiveTranscodePlan, playID: id,
                sourceStreamEpoch: sourceStreamEpoch,
                shouldRecordPlaybackStart: shouldRecordPlaybackStart
            ) { return }
            // The download had been receiving audio and then went quiet: the
            // network works but cannot keep up. Stay on this item.
            if let delivered = CloudPlaybackSource.lastTransferUptime(sourceID: song.sourceID),
               delivered > downloadStartedAt {
                stopStartForRemoteFailure(song: song, failure: .tooSlow)
                return
            }
            showPlaybackError(String(localized: "playback_error_connection"))
            isLoading = false
            await autoAdvanceAfterFailure()
        } catch {
            await cancelAndAwaitStreamingDownloadPreparation(id: preparationID)
            guard !Task.isCancelled, playID == id else { return }
            plog("⚠️ StreamingDownload failed for '\(song.title)': \(error.localizedDescription)")
            if NetworkPathState.isUnavailable, CloudPlaybackSource.isConnectivityFailure(error) {
                stopStartForRemoteFailure(song: song, failure: .noConnection)
                return
            }
            if await retryAdaptiveTranscodeAfterStartupFailure(
                song: song, failedPlan: adaptiveTranscodePlan, playID: id,
                sourceStreamEpoch: sourceStreamEpoch,
                shouldRecordPlaybackStart: shouldRecordPlaybackStart
            ) { return }
            if isNetworkTimeout(error) {
                showPlaybackError(String(localized: "playback_error_connection"))
                isLoading = false
                await autoAdvanceAfterFailure()
                return
            }
            // Fallback to AssetReader decoder (for non-SSL failures)
            plog("↳ Trying AssetReader fallback...")
            await playWithFallbackDecoder(
                song: song,
                url: url,
                outputFormat: outputFormat,
                playID: id,
                shouldRecordPlaybackStart: shouldRecordPlaybackStart
            )
        }
    }

    func retryAdaptiveTranscodeAfterStartupFailure(
        song: Song,
        failedPlan: SourceTranscodePlan,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        shouldRecordPlaybackStart: Bool = true
    ) async -> Bool {
        guard failedPlan.isTranscode else { return false }
        func stillOwnsPlayback() -> Bool {
            !Task.isCancelled
                && CloudPlaybackSource.isStreamEpochTicketCurrent(
                    sourceID: song.sourceID, ticket: sourceStreamEpoch
                )
                && isLocalTransportStartAuthorized(
                    playID: id, itemID: song.id, trigger: "transcode-startup-fallback"
                )
        }
        guard stillOwnsPlayback() else { return true }
        adaptiveTranscodeFallbackPlayID = id
        guard let manager = sourceManager,
              let fallbackPlan = AdaptiveStreamQualityPolicy.fallbackPlan(
                after: failedPlan,
                requiresServerTranscode: SubsonicSource.requiresServerTranscode(song.fileFormat)
              ) else {
            suspendPlaybackAfterFailure(
                reason: "transcode-fallback-exhausted",
                message: String(localized: "playback_error_decode")
            )
            return true
        }
        do {
            let fallbackURL = try await manager.resolveURL(
                for: song, transcodePlanOverride: fallbackPlan
            )
            guard stillOwnsPlayback() else { return true }
            let resolvedPlan = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: fallbackURL)
            // A connector must not send us back to the rejected transcode.
            guard resolvedPlan == fallbackPlan || resolvedPlan == .original else {
                throw AudioDecoderError.decodingFailed("transcode fallback plan unavailable")
            }
            plog("↳ Retrying current song after transcode failure: \(failedPlan) → \(resolvedPlan)")
            await playFromURL(
                song: song, url: fallbackURL, playID: id,
                sourceStreamEpoch: sourceStreamEpoch,
                bypassSystemMediaPlayback: true,
                shouldRecordPlaybackStart: shouldRecordPlaybackStart
            )
        } catch {
            guard stillOwnsPlayback() else { return true }
            plog("⚠️ Transcode fallback resolution failed: \(error.localizedDescription)")
            suspendPlaybackAfterFailure(
                reason: "transcode-fallback-resolution-failed",
                message: String(localized: "playback_error_connection")
            )
        }
        return true
    }

    /// Prefetch the next song in the queue to local cache for instant playback.
    /// Decode any URL produced by `resolvedURL`, transparently handling
    /// the `primuse-stream://` custom scheme by building a fresh
    /// `CloudPlaybackSource` InputSource. Crossfade/gapless/seek paths all
    /// go through here so they stay correct when the source is a cloud
    /// streaming song.
    /// Build the duration-rewrite callback for a song. Every decode
    /// path (fresh play, crossfade prefetch, seek) routes through this
    /// so the first time SFB sees the full stream we capture the real
    /// PCM frame count and rewrite the library — backfill's
    /// 256KB-head estimate (especially for raw MP3) is replaced by
    /// the authoritative value, and the row's displayed time is
    /// correct from then on.
    func makeResolveLengthCallback(for song: Song) -> @Sendable (TimeInterval) -> Void {
        let songID = song.id
        let songTitle = song.title
        // A copy playing a range is as long as its range; the file is as
        // long as the whole song.
        let storedDuration = song.withoutAppliedPlaybackRange.duration
        let fileSize = song.fileSize
        let bitRate = song.bitRate
        let fileFormat = song.fileFormat
        let formatRequiresCompleteLocalFile = FileFormatRouter.requiresCompleteLocalFile(fileFormat)
        let cueStart = song.cueStartTime
        let cueEnd = song.cueEndTime
        let hasUnlocatedCueTrack = song.isCueTrack && cueStart == nil
        return { [weak self] resolved in
            guard resolved > 0, !hasUnlocatedCueTrack else { return }
            if cueStart == nil, AudioDurationPolicy.shouldIgnoreResolvedDuration(
                resolved: resolved,
                stored: storedDuration,
                fileSize: fileSize,
                bitRateKbps: bitRate,
                format: fileFormat,
                formatRequiresCompleteLocalFile: formatRequiresCompleteLocalFile
            ) {
                plog(String(format: "⚠️ Ignoring implausible SFB duration for '%@': %.1fs (stored %.1fs, size=%lldKB) — likely partial cloud read",
                            songTitle, resolved, storedDuration, fileSize / 1024))
                return
            }
            // The decoder reports the physical image length. Translate that
            // into a CUE segment length; for the final track the image end is
            // its implicit end boundary.
            let effectiveDuration: TimeInterval
            if let cueStart {
                effectiveDuration = max(0, (cueEnd ?? resolved) - cueStart)
            } else {
                effectiveDuration = resolved
            }
            guard effectiveDuration > 0 else { return }
            // Skip rewrite when the parser/backfill already had it
            // right (within 5%) — avoids library churn + UI thrash
            // for songs with a clean LAME header or m4a `mvhd`.
            let needsRewrite = storedDuration <= 0
                || abs(storedDuration - effectiveDuration) / max(effectiveDuration, 1) > 0.05
            guard needsRewrite else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.applyResolvedDuration(effectiveDuration, toSongID: songID) {
                    self.updateNowPlayingInfo()
                }
                // A medley slice reports the slice's length; the song itself
                // is as long as it always was.
                if !self.medleySongIDs.contains(songID),
                   let library = self.library, var existing = library.storedSong(id: songID) {
                    existing.duration = effectiveDuration
                    library.replaceSong(existing)
                }
                plog(String(format: "🎵 Decoder resolved duration for '%@': %.1fs (was %.1fs) — rewrote library", songTitle, effectiveDuration, storedDuration))
            }
        }
    }

    /// Preparation stores `Song` by value, so metadata backfill or the decoder
    /// can update the library without changing the pending handoff snapshot.
    /// Merge the newest usable duration immediately before playback ownership
    /// moves to that snapshot.
    func songRefreshingLatestDuration(_ song: Song) -> Song {
        // A medley slice's duration is the slice, not the library's length;
        // a song playing its range ends at the range end.
        guard !medleySongIDs.contains(song.id), song.appliedPlaybackRange == nil else { return song }
        var refreshed = song
        refreshed.duration = AudioDurationPolicy.playbackHandoffDuration(
            snapshot: song.duration,
            latestLibrary: library?.song(id: song.id)?.duration
        )
        return refreshed
    }

    /// Keep every occurrence of a song in the queue aligned with an
    /// authoritative decoder duration. Returning true tells the caller that
    /// the active Now Playing state also changed and must be republished.
    @discardableResult
    func applyResolvedDuration(
        _ resolved: TimeInterval,
        toSongID songID: String
    ) -> Bool {
        let sanitized = resolved.sanitizedDuration
        guard sanitized > 0 else { return false }

        let updatedCurrentSong = currentSong?.id == songID
        if updatedCurrentSong {
            if let applied = currentSong?.appliedPlaybackRange {
                // Playing a range: the song still ends at the range end
                // unless the file turned out shorter.
                let end = min(applied.end, sanitized)
                duration = end
                currentSong?.duration = end
            } else {
                duration = sanitized
                currentSong?.duration = sanitized
            }
        }
        for index in queueEntries.indices where queueEntries[index].song.id == songID {
            queueEntries[index].song.duration = sanitized
        }
        return updatedCurrentSong
    }

    func decodeStream(
        for song: Song,
        url: URL,
        outputFormat: AVAudioFormat,
        sourceStreamEpoch: UInt64, openingSkip: TimeInterval = 0
    ) async -> AudioBufferStream? {
        if url.scheme == SourceManager.cloudStreamingScheme
            || url.scheme == "http"
            || url.scheme == "https" {
            guard CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: song.sourceID,
                ticket: sourceStreamEpoch
            ) else { return nil }
        }
        let onResolveLength = makeResolveLengthCallback(for: song)
        // The next CUE track or medley slice opens at its start, not the file top; 存的过渡再往后跳 openingSkip。
        let sliceStart = decoderStartTime(for: song) + openingSkip
        let startingAt: TimeInterval? = sliceStart > 0 ? sliceStart : nil

        let rawStream: AudioBufferStream?
        if url.scheme == SourceManager.cloudStreamingScheme {
            // Prefer fully-cached file if available (skips streaming overhead).
            if let cached = sourceManager?.cachedURL(for: song) {
                if await usesFFmpegDecoder(for: song, url: cached) {
                    rawStream = ffmpegDecoder.decode(
                        from: cached,
                        outputFormat: outputFormat,
                        startingAt: startingAt,
                        onResolveSourceLength: onResolveLength
                    )
                } else {
                    rawStream = nativeDecoder.decode(
                        from: cached,
                        outputFormat: outputFormat,
                        startingAt: startingAt,
                        onResolveSourceLength: onResolveLength
                    )
                }
                return rawStream.map {
                    transitionPreparedStream($0, for: song, sourceStartTime: sliceStart, completeFileURL: cached)
                }
            }
            if FileFormatRouter.requiresCompleteLocalFile(song.fileFormat) { return nil }
            guard let manager = sourceManager,
                  let inputSource = try? await manager.makeStreamingInputSource(
                      for: song,
                      cacheEnabled: playbackSettings.audioCacheEnabled,
                      expectedStreamEpoch: sourceStreamEpoch
                  ) else {
                return nil
            }
            rawStream = nativeDecoder.decode(from: inputSource, outputFormat: outputFormat, startingAt: startingAt, onResolveSourceLength: onResolveLength, lengthCanWait: song.duration > 0)
            return rawStream.map { transitionPreparedStream($0, for: song, sourceStartTime: sliceStart) }
        }
        if url.scheme == "http" || url.scheme == "https" {
            if let cached = sourceManager?.cachedURL(for: song) {
                if await usesFFmpegDecoder(for: song, url: cached) {
                    rawStream = ffmpegDecoder.decode(
                        from: cached,
                        outputFormat: outputFormat,
                        startingAt: startingAt,
                        onResolveSourceLength: onResolveLength
                    )
                } else {
                    rawStream = nativeDecoder.decode(
                        from: cached,
                        outputFormat: outputFormat,
                        startingAt: startingAt,
                        onResolveSourceLength: onResolveLength
                    )
                }
                return rawStream.map {
                    transitionPreparedStream($0, for: song, sourceStartTime: sliceStart, completeFileURL: cached)
                }
            }
            if FileFormatRouter.requiresCompleteLocalFile(song.fileFormat) { return nil }
            if SourceManager.isTranscodedStreamURL(url), assetReaderDecoder.canDecode(url: url) {
                // 服务端转码流: 渐进 AVAssetReader, 不走已知大小的 Range / 缓存。
                rawStream = assetReaderDecoder.decode(from: url, outputFormat: outputFormat)
                // No seek here: the stream still starts at the top of the file.
                return rawStream.map { transitionPreparedStream($0, for: song) }
            }
            if let inputSource = await makeHTTPStreamingInputSource(
                for: song,
                url: url,
                sourceStreamEpoch: sourceStreamEpoch
            ) {
                rawStream = nativeDecoder.decode(from: inputSource, outputFormat: outputFormat, startingAt: startingAt, onResolveSourceLength: onResolveLength, lengthCanWait: song.duration > 0)
                return rawStream.map { transitionPreparedStream($0, for: song, sourceStartTime: sliceStart) }
            }
            return nil
        }
        if await usesFFmpegDecoder(for: song, url: url) {
            rawStream = ffmpegDecoder.decode(
                from: url,
                outputFormat: outputFormat,
                startingAt: startingAt,
                onResolveSourceLength: onResolveLength
            )
        } else {
            rawStream = nativeDecoder.decode(
                from: url,
                outputFormat: outputFormat,
                startingAt: startingAt,
                onResolveSourceLength: onResolveLength
            )
        }
        return rawStream.map {
            transitionPreparedStream(
                $0,
                for: song,
                sourceStartTime: sliceStart,
                completeFileURL: url.isFileURL ? url : nil
            )
        }
    }

    func resetSmartMixAnalysis(for songID: String) {
        smartMixPlatformAnalysisTasks[songID]?.task.cancel()
        smartMixPlatformAnalysisTasks[songID] = nil
        smartMixAnalyses[songID] = nil
    }

    func storeSmartMixAnalysis(
        _ analysis: SmartMixTrackAnalysis,
        for songID: String
    ) {
        if let existing = smartMixAnalyses[songID] {
            if existing.backend == .musicUnderstanding,
               analysis.backend != .musicUnderstanding {
                return
            }
            if existing.backend == analysis.backend {
                let existingConfidence = existing.tempo?.confidence ?? 0
                let incomingConfidence = analysis.tempo?.confidence ?? 0
                guard analysis.analyzedDuration > existing.analyzedDuration + 0.1
                        || incomingConfidence > existingConfidence else {
                    return
                }
            }
        }
        if smartMixAnalyses.count >= 64,
           smartMixAnalyses[songID] == nil,
           let oldestKey = smartMixAnalyses.keys.first {
            smartMixAnalyses[oldestKey] = nil
        }
        smartMixAnalyses[songID] = analysis
    }

    func scheduleMusicUnderstandingAnalysis(
        for songID: String,
        completeFileURL: URL
    ) {
        #if canImport(MusicUnderstanding)
        guard completeFileURL.isFileURL else { return }
        if #available(iOS 27.0, macOS 27.0, tvOS 27.0, *) {
            #if os(macOS)
            let supportsBackgroundGPUExecution = true
            #else
            // Checking the current scene phase would still allow GPU analysis
            // to race with locking the screen or leaving the app.
            let supportsBackgroundGPUExecution = false
            #endif
            guard SmartMixAnalysisBackendPolicy.preferredBackend(
                operatingSystemMajorVersion: ProcessInfo.processInfo
                    .operatingSystemVersion.majorVersion,
                musicUnderstandingAvailable: true,
                supportsBackgroundGPUExecution: supportsBackgroundGPUExecution,
                assetAccess: .completeFile
            ) == .musicUnderstanding else { return }

            let taskID = UUID()
            let task = Task { [weak self] in
                defer {
                    if self?.smartMixPlatformAnalysisTasks[songID]?.id == taskID {
                        self?.smartMixPlatformAnalysisTasks[songID] = nil
                    }
                }
                do {
                    let analysis = try await MusicUnderstandingSmartMixAnalyzer.analyze(
                        fileURL: completeFileURL
                    )
                    try Task.checkCancellation()
                    guard let self,
                          self.smartMixPlatformAnalysisTasks[songID]?.id == taskID else {
                        return
                    }
                    self.storeSmartMixAnalysis(analysis, for: songID)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    plog(
                        "Music Understanding analysis failed "
                            + "\(String(songID.prefix(8))): \(error.localizedDescription)"
                    )
                }
            }
            smartMixPlatformAnalysisTasks[songID] = SmartMixPlatformAnalysisTask(
                id: taskID,
                task: task
            )
        }
        #endif
    }

    /// Where the decoder should open `song`: the range start for a song
    /// playing its playback range, otherwise the CUE INDEX 01 or medley slice
    /// start (both live in `cueStartTime`), otherwise the top of the file.
    /// Decoding a CUE track from the image start meant reading every track
    /// before it first — seconds per track over a NAS Range stream.
    func decoderStartTime(for song: Song) -> TimeInterval {
        if song.appliedPlaybackRange != nil {
            return max(0, song.playbackMediaWindow.start ?? 0)
        }
        return max(0, song.cueStartTime ?? 0)
    }

    func segmented(
        _ stream: AudioBufferStream,
        for song: Song,
        sourceStartTime: TimeInterval = 0
    ) -> AudioBufferStream {
        let window = song.playbackMediaWindow
        return AudioSegmentStream.trim(
            stream,
            startTime: window.start.map { max(0, $0 - sourceStartTime) },
            endTime: window.end.map { max(0, $0 - sourceStartTime) }
        )
    }

    /// - Parameter readAheadSuspended: open the stream ahead of playback (the
    ///   prepared next song); it reads only what its decoder asks for.
    func makeHTTPStreamingInputSource(
        for song: Song,
        url: URL,
        sourceStreamEpoch: UInt64,
        readAheadSuspended: Bool = false
    ) async -> InputSource? {
        // 兜底: 服务端转码流的长度与 song.fileSize 无关, 一旦按它做 Range
        // 就会读越界, 还会把转码字节写进原文件的持久缓存。调用方本来都在
        // 更早处分流了, 这里是最后一道闸。
        guard !SourceManager.isTranscodedStreamURL(url) else { return nil }
        guard song.fileSize > 0,
              url.scheme == "http" || url.scheme == "https",
              CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: song.sourceID,
                ticket: sourceStreamEpoch
              ) else { return nil }
        // Opening ahead of playback is pointless once playback has the song,
        // and its cleanup below must never end that session.
        if readAheadSuspended, sourceManager?.hasLiveStreamingSession(for: song) == true {
            return nil
        }
        func cleanUpFailedSession() {
            guard !(readAheadSuspended && sourceManager?.hasLiveStreamingSession(for: song) == true) else {
                return
            }
            sourceManager?.finalizeStreamingSession(for: song)
        }

        guard let prepared = await sourceManager?.prepareHTTPStreamingCache(
            for: song,
            prefersPersistentCache: playbackSettings.audioCacheEnabled
        ) else { return nil }
        let cacheURL = prepared.url
        let cacheRelativePath = prepared.relativePath
        let persistentCacheAllowed = prepared.persistOnComplete

        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: song.sourceID,
            ticket: sourceStreamEpoch
        ) else {
            cleanUpFailedSession()
            return nil
        }

        let inputSource = CloudPlaybackSource.makeHTTPInputSource(
            song: song,
            url: url,
            totalLength: song.fileSize,
            cacheURL: cacheURL,
            streamEpoch: sourceStreamEpoch,
            persistOnComplete: persistentCacheAllowed,
            cacheRelativePath: cacheRelativePath,
            readAheadSuspended: readAheadSuspended
        )
        if inputSource == nil {
            cleanUpFailedSession()
        }
        return inputSource
    }

    /// Standalone music videos are commonly scanned before their container
    /// duration is known. Persist AVPlayer's authoritative value once so the
    /// library, queue, Now Playing state, and scrobble threshold agree.
    private func applyResolvedMusicVideoDuration(_ resolved: TimeInterval, playID id: UUID) {
        guard playID == id, resolved.isFinite, resolved > 0 else { return }
        let sanitized = resolved.sanitizedDuration
        duration = sanitized

        guard var song = currentSong,
              song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song) else { return }
        // The metadata backfill may have refreshed currentSong before this
        // observer fires, while the already-created scrobble session still
        // retains its original nil duration. Always offer the resolved value;
        // ScrobbleService deduplicates unchanged updates.
        ScrobbleService.shared.handlePlaybackDurationResolved(songID: song.id, duration: sanitized)
        let stored = song.duration.sanitizedDuration
        let needsRewrite = stored <= 0
            || abs(stored - sanitized) / max(sanitized, 1) > 0.05
        guard needsRewrite else { return }

        song.duration = sanitized
        currentSong = song
        if let queueIndex = queueEntries.firstIndex(where: { $0.song.id == song.id }) {
            queueEntries[queueIndex].song.duration = sanitized
        }

        if let library, var storedSong = library.storedSong(id: song.id) {
            storedSong.duration = sanitized
            library.replaceSong(storedSong)
        }
        updateNowPlayingInfo()
        updatePlaybackState()
        plog(String(format: "🎞️ MV resolved real duration for '%@': %.1fs (was %.1fs)", song.title, sanitized, stored))
    }

    func decoderKind(for song: Song, url: URL) async -> DecoderKind {
        if embeddedKaraokeFile?.url == url { return .native }
        if url.scheme == SourceManager.cloudStreamingScheme { return .cloudStream }
        if url.scheme == "http" || url.scheme == "https" {
            // 按网络转码的流走「整曲下载后解码」, 这里必须报同一种 ——
            // gapless / crossfade 的准入是按这个返回值判的, 报错种类会让它们
            // 拿一条根本不会被这么解码的流去做准备。
            if SourceManager.isAdaptiveTranscodedStreamURL(url) { return .streaming }
            if SourceManager.isTranscodedStreamURL(url) { return .assetReader }
            return song.fileSize > 0 ? .httpStream : .streaming
        }
        return await usesFFmpegDecoder(for: song, url: url) ? .ffmpeg : .native
    }

    func usesFFmpegDecoder(for song: Song, url: URL) async -> Bool {
        // 离线副本的 AAC / MP3 / Opus 均走原生解码，不沿用原文件的格式。
        if OfflineCompactArtifact.isCompactURL(url) || url.deletingLastPathComponent().lastPathComponent == AdaptiveStreamQualityPolicy.transcodeCacheDirectoryName { return false }
        // Persisted format knowledge is authoritative and avoids re-reading a
        // dead mount merely to rediscover DTS-CD content.
        if FileFormatRouter.decoder(for: song.fileFormat) is FFmpegAudioDecoder {
            return true
        }
        if url.isFileURL, url.pathExtension.caseInsensitiveCompare("wav") == .orderedSame {
            return await ffmpegCanDecodeOffMain(url)
        }
        if nativeDecoder.canDecode(url: url) { return false }
        return await ffmpegCanDecodeOffMain(url)
    }

    func probeRemoteWAVPayload(
        for song: Song,
        playbackURL: URL
    ) async -> RemoteWAVPlaybackPolicy.ProbeOutcome {
        do {
            let prefix: Data
            if song.sourceID == "dlna" {
                prefix = try await SourceManager.fetchRemoteMetadataRange(
                    url: playbackURL,
                    offset: 0,
                    length: 256 * 1024,
                    intent: .bulkBounded
                )
            } else {
                guard let manager = sourceManager else { return .unavailable }
                if let seeded = await manager.prewarmedBytes(for: song, offset: 0, length: 256 * 1024) {
                    prefix = seeded
                } else {
                    prefix = try await manager.fetchMetadataRange(
                        for: song,
                        offset: 0,
                        length: 256 * 1024
                    )
                }
            }
            guard !prefix.isEmpty else { return .unavailable }
            return FFmpegAudioDecoder.dataContainsDTSSync(prefix) ? .dts : .pcm
        } catch {
            plog("Remote WAV content probe unavailable: \(error.localizedDescription)")
            return .unavailable
        }
    }

    func ffmpegCanDecodeOffMain(_ url: URL) async -> Bool {
        do {
            return try await ffmpegDecoder.canDecodeAsync(url: url)
        } catch {
            // A failed/timeout probe is not proof that a WAV is PCM. Prefer the
            // bounded FFmpeg path so DTS carrier bytes can never reach Native
            // WAV playback as audible noise; the decode error remains visible.
            plog("FFmpeg content probe unavailable: \(error.localizedDescription)")
            return true
        }
    }

    func prefetchNextSong() {
        refillQueueFromContinuationIfNeeded()
        scheduleAutoContinuationIfNeeded()
        synchronizeAppleMusicQueue()
        prefetchTask?.cancel()
        plannedSuccessorEntryID = nextQueueEntryInQueue()?.id
        discardPreparedStartIfSuccessorChanged()
        // Learn now whether the sources further down the queue can be reached,
        // so traversal steps over them instead of failing on each one.
        sourceManager?.discoverPlaybackSourceAvailability(
            for: Set(queueEntries.map(\.song.sourceID))
        )
        // Prefetch 接下来几首,而不是只 1 首 —— 用户连续 next 切歌时
        // (4-5s/次), 单首 prefetch chain 来不及, 第 2、3 首切到时 partial
        // 还是空, SFB 现拉 1MB chunk 卡 2-3s。数量由 ST-01 设置页控制,
        // 按流量计费的网络上只取紧接着的两首。
        // 播客单集不属于任何音乐源,源的预取够不着它;改为提前探好下一集的音频地址。
        prefetchUpcomingPodcastEpisode()
        let nextSongs = nextSongsInQueue(
            count: UpcomingPlaybackPrefetchPolicy.plannedSongCount(
                configured: playbackSettings.prewarmQueueCount,
                isMeteredNetwork: NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained
            )
        ).filter { !PodcastPlaybackSong.isEpisode($0) }
        var retainedSongIDs = Set(nextSongs.map(\.id))
        if let currentSong { retainedSongIDs.insert(currentSong.id) }
        sourceManager?.cancelBackgroundAudioCaching(keeping: retainedSongIDs)
        refineUpcomingMedleySlices()
        prefetchReplayGain(upcoming: nextSongs)
        guard !nextSongs.isEmpty else { return }

        // A medley blends into each slice mid-file, which only works on audio
        // already on this device: fetch the next two whole.
        let completeFileIDs = isMedleyActive ? Set(nextSongs.prefix(2).map(\.id)) : []
        // 严格按顺序一首一首来: 下一首的开头(约 20 秒)先到位, 后面的歌只取
        // 能打开文件的那一小段; 每一步都先等当前这首的读取空下来。
        // 下一首的种子到位之后, 再把它打开、解出开头一两秒放在内存里, 点下一首或
        // 播完时直接接上。已经打开的那首, 种子在它自己的会话里, 不再重复预取。
        let iCloudPrefetchLimit = UbiquitousPlaybackDownloadPolicy.upcomingPrefetchCount(
            configured: playbackSettings.prewarmQueueCount,
            isMeteredNetwork: NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained
        )
        prefetchTask = Task {
            for (rank, song) in nextSongs.enumerated() {
                if Task.isCancelled { return }
                if song.id == currentSong?.id { continue }
                if song.id == preparedStart?.song.id || song.id == preparingStartSongID { continue }
                if rank < iCloudPrefetchLimit { await requestICloudDownloadForUpcomingLocalSong(song) }
                if sourceManager?.cachedPlaybackURL(for: song) != nil { continue }
                if sourceManager?.isSourceManuallyOffline(song.sourceID) == true { continue }
                plog("⏩ Prefetching queued song #\(rank + 1): \(song.title)")
                await sourceManager?.cacheForUpcomingPlayback(
                    song: song,
                    cacheEnabled: playbackSettings.audioCacheEnabled,
                    prefersCompleteFile: completeFileIDs.contains(song.id),
                    queueRank: rank
                )
                if rank == 0, !Task.isCancelled { schedulePreparedStart() }
            }
        }
    }

    /// 返回 queue 接下来 N 首 (考虑 shuffle / repeat all)。N 首之间不重复。
    /// 用于 prefetch chain — 让用户连续 next 时也能命中 prewarm。
    /// The song an automatic advance will play next, in the same order the
    /// audio prefetch uses.
    var upcomingSongInQueue: Song? {
        nextSongsInQueue(count: 1).first
    }

    func nextSongsInQueue(count: Int) -> [Song] {
        guard !queueEntries.isEmpty, count > 0 else { return [] }
        if repeatMode == .one { return [] }

        var result: [Song] = []
        var seenIDs = Set<String>()
        if let cur = currentSong { seenIDs.insert(cur.id) }

        for target in upcomingQueueTraversalTargets(maximumCount: count) {
            let song = queueEntries[target.queueIndex].song
            guard seenIDs.insert(song.id).inserted else { continue }
            result.append(song)
            if result.count == count { break }
        }
        return result
    }

    /// Broad fallback playback. A local file gets FFmpeg first; progressive
    /// remote media uses AVAssetReader because FFmpeg is intentionally opened
    /// only on complete, seekable files in this architecture.
    private func playWithFallbackDecoder(
        song: Song,
        url: URL,
        outputFormat: AVAudioFormat,
        playID id: UUID,
        shouldRecordPlaybackStart: Bool = true
    ) async {
        guard playID == id else { return }
        let useFFmpeg: Bool
        if url.isFileURL {
            useFFmpeg = await ffmpegCanDecodeOffMain(url)
        } else {
            useFFmpeg = false
        }
        guard playID == id else { return }
        guard useFFmpeg || assetReaderDecoder.canDecode(url: url) else {
            plog("⚠️ No decoder available for '\(song.title)'")
            if await refetchAfterUndecodableCachedAudio(
                song: song, url: url, playID: id, failure: "no fallback decoder"
            ) { return }
            showPlaybackError(String(localized: "playback_error_format"))
            isLoading = false
            await autoAdvanceAfterFailure()
            return
        }

        let fallbackName = useFFmpeg ? "FFmpeg" : "AVAssetReader"
        plog("↳ \(fallbackName) fallback for '\(song.title)' url=\(url.scheme ?? "")://... ext=\(url.pathExtension)")

        // FFmpeg opens a local CUE track at its start; AVAssetReader decodes
        // from the top and the trim drops what comes before.
        let ffmpegStart = useFFmpeg ? decoderStartTime(for: song) : 0
        let fallbackStream = smartSpeedProcessed(
            segmented(
                useFFmpeg
                    ? ffmpegDecoder.decode(
                        from: url,
                        outputFormat: outputFormat,
                        startingAt: ffmpegStart > 0 ? ffmpegStart : nil,
                        onResolveSourceLength: nil
                    )
                    : assetReaderDecoder.decode(from: url, outputFormat: outputFormat),
                for: song,
                sourceStartTime: ffmpegStart
            ),
            for: song
        )
        let iteratorBox = BufferIteratorBox(fallbackStream.makeAsyncIterator())

        do {
            guard let firstBuffer = try await awaitFirstBuffer(
                from: iteratorBox,
                timeoutSeconds: Self.remoteFallbackFirstBufferTimeoutSeconds
            ) else {
                guard playID == id else { return }
                // 只截一段播(CUE 分轨、播放时间段)时没有声音, 可能只是时间点落在文件外, 不算缓存坏了。
                let window = song.playbackMediaWindow
                if window.start == nil, window.end == nil,
                   await refetchAfterUndecodableCachedAudio(
                    song: song, url: url, playID: id, failure: "\(fallbackName) produced no audio"
                   ) { return }
                isLoading = false
                await autoAdvanceAfterFailure()
                return
            }
            guard playID == id else { return }

            plog("↳ \(fallbackName) firstBuffer: frames=\(firstBuffer.frameLength) format=sr\(firstBuffer.format.sampleRate)/ch\(firstBuffer.format.channelCount)")
            activeDecoderKind = useFFmpeg ? .ffmpeg : .assetReader
            // Check if buffer has actual audio data (not all zeros)
            if let channelData = firstBuffer.floatChannelData?[0] {
                let frameCount = Int(firstBuffer.frameLength)
                var maxSample: Float = 0
                for i in 0..<min(frameCount, 1000) {
                    maxSample = max(maxSample, abs(channelData[i]))
                }
                plog("↳ AssetReader firstBuffer maxSample=\(maxSample) (0 = silence/broken)")
            }
            let gate = DecodedBufferGate(
                maxBufferedDuration: activeDecodedAudioLookahead,
                maxBufferedBytes: Self.maxInFlightDecodedBytes,
                maxBufferCount: Self.maxInFlightDecodedBufferCount
            )
            await scheduleTrackedDecodedBuffer(firstBuffer, gate: gate)
            guard !Task.isCancelled, playID == id else {
                await gate.drain()
                return
            }
            installDecodedBufferGate(gate, playID: id)
            hasPreparedLocalPlayback = true
            adaptiveTranscodeFallbackPlayID = nil
            guard isLocalTransportStartAuthorized(
                playID: id,
                itemID: song.id,
                trigger: "fallback-first-buffer"
            ) else {
                audioEngine.stopPlayback()
                hasPreparedLocalPlayback = false
                isLoading = false
                isPlaying = false
                needsPlaybackRecovery = currentSong?.id == song.id && !isAtTrackEnd
                pendingRecoveryTime = currentTime
                await gate.drain()
                republishNowPlayingSurfaces()
                return
            }
            audioEngine.timelineOrigin = song.appliedPlaybackRange?.start ?? 0
            let initialProgramVolume = await targetProgramVolume(for: song, url: url, allowFileRead: url.isFileURL)
            guard !Task.isCancelled, playID == id else { await gate.drain(); return }
            audioEngine.applyProgramVolume(initialProgramVolume)
            let didStartPlayback = audioEngine.play()
            logPlayStage("playing (fallback decoder)", playID: id)

            // Fetch duration asynchronously
            if duration <= 0 && !song.isCueTrack {
                Task {
                    let info: AudioFileInfo?
                    if useFFmpeg {
                        info = try? await self.ffmpegDecoder.fileInfo(for: url)
                    } else {
                        info = await self.assetReaderDecoder.fileInfo(for: url)
                    }
                    if let info {
                        guard self.playID == id else { return }
                        self.duration = info.duration.sanitizedDuration
                        self.updateNowPlayingInfo()
                    }
                }
            }

            isPlaying = didStartPlayback
            isLoading = false
            if didStartPlayback {
                clearPendingPlaybackRecovery()
                if shouldRecordPlaybackStart {
                    library?.recordPlayback(of: song.id)
                    ScrobbleService.shared.handlePlaybackStarted(song: song)
                    PlayHistoryStore.shared.beginSession(song: song)
                }
                startTimeUpdater()
            } else {
                showPlaybackError(String(localized: "playback_error_decode"))
                stopTimeUpdater()
            }
            updateNowPlayingInfo()
            updateNowPlayingArtworkIfNeeded()
            updatePlaybackState()

            // Background-cache file for offline playback
            if !isExternalURLItem(song) {
                sourceManager?.cacheInBackground(song: song, cacheEnabled: playbackSettings.audioCacheEnabled)
            }

            // Decode remaining buffers with track-end detection
            decodingTask = Task { [id, iteratorBox, gate] in
                var lastBuffer: AVAudioPCMBuffer?
                defer { Task { await gate.drain() } }

                // 稳态解码泵整体移出 MainActor: 循环本身不再读主 actor 状态, 归属改由
                // pumpLease 逐块回答; 收尾逻辑仍留在外层这个主 actor Task 里。
                let loop = DecodedBufferSchedulingLoop<AVAudioPCMBuffer, UUID>(
                    playID: id,
                    lease: self.pumpLease,
                    gate: gate,
                    measure: { buffer in
                        DecodedBufferMeasurement(
                            duration: Self.decodedBufferDuration(buffer),
                            byteCount: Self.decodedBufferByteCount(buffer)
                        )
                    },
                    schedule: { [audioEngine = self.audioEngine] buffer, release in
                        audioEngine.scheduleDecodedBuffer(
                            buffer, on: .primary, completionCallbackType: .dataPlayedBack
                        ) { _ in release() }
                    }
                )
                let loopTask = Task.detached(priority: .userInitiated) {
                    await loop.run(next: { try await iteratorBox.next() })
                }
                let outcome = await withTaskCancellationHandler {
                    await loopTask.value
                } onCancel: {
                    loopTask.cancel()
                }

                switch outcome {
                case .cancelled, .lostOwnership:
                    return
                case .completed(let buffer, _):
                    lastBuffer = buffer
                case .failed(let error, let buffer, _):
                    lastBuffer = buffer
                    if !Task.isCancelled {
                        plog("⚠️ \(fallbackName) fallback decode error: \(error.localizedDescription)")
                    }
                }

                if let finalBuffer = lastBuffer {
                    guard !Task.isCancelled else { return }
                    if self.scheduleOutgoingCrossfadeTailBuffer(finalBuffer, playID: id) { return }
                    guard self.playID == id else { return }
                    await self.scheduleDecodedFinalBuffer(finalBuffer, playID: id)
                }
            }
        } catch is CancellationError {
            guard !Task.isCancelled, playID == id else { return }
            plog("⚠️ \(fallbackName) fallback first-buffer timeout for '\(song.title)' after \(Self.remoteFallbackFirstBufferTimeoutSeconds)s")
            showPlaybackError(String(localized: "playback_error_connection"))
            isLoading = false
            await autoAdvanceAfterFailure()
        } catch {
            guard !Task.isCancelled, playID == id else { return }
            plog("⚠️ \(fallbackName) fallback also failed: \(error.localizedDescription)")
            if await refetchAfterUndecodableCachedAudio(
                song: song, url: url, playID: id, failure: "\(fallbackName): \(error.localizedDescription)"
            ) { return }
            isLoading = false
            await autoAdvanceAfterFailure()
        }
    }

    /// #48: 从本机音频缓存起播, 原生解码器和兜底解码器都解不出来 —— 这份缓存副本多半坏了
    /// (写到一半、被截断、源上的文件换过)。删掉它、从源头重新起播这一首, 而不是每次播到都跳过;
    /// 每首每次启动只重取一次, 重取再失败就照原来的失败处理走。
    /// 返回 true 表示已经接手, 调用方不再走失败处理。
    private func refetchAfterUndecodableCachedAudio(
        song: Song,
        url: URL,
        playID id: UUID,
        failure: String
    ) async -> Bool {
        guard playID == id, url.isFileURL, let sourceManager else { return false }
        // 只认这首歌在音频缓存里的那份: 解析地址时缓存命中返回的就是它。本机源、播客下载、
        // Apple Music 本地文件不在音频缓存里, 路径对不上。
        let playedFromAudioCache = sourceManager.cachedPlaybackURL(for: song).map {
            $0.standardizedFileURL.resolvingSymlinksInPath().path
                == url.standardizedFileURL.resolvingSymlinksInPath().path
        } ?? false
        let sourceType = playbackMetadataSourceType?(song.sourceID)
        // 光盘镜像的分轨是从整张镜像切出来的, 删掉的不是这份; 外部地址没有源可重取。
        let sourceIsRefetchable = !song.isDiscImageTrack
            && !isExternalURLItem(song)
            && sourceType != .local
            && sourceType != .appleMusicLibrary
        let decision = UndecodableCachedAudioPolicy.decision(
            playedFromAudioCache: playedFromAudioCache,
            sourceIsRefetchable: sourceIsRefetchable,
            cacheFileIsReadable: FileManager.default.isReadableFile(atPath: url.path),
            alreadyRefetched: undecodableCacheRefetches.hasRefetched(songID: song.id)
        )
        guard decision == .discardAndRefetch else {
            if playedFromAudioCache {
                plog("Undecodable cached audio for '\(song.title)' keeps failure handling: \(decision)")
            }
            return false
        }
        // 和 AlwaysDownloadCoordinator 一样按 filePath 现算缓存的相对路径。
        let relativePath = "\(song.sourceID)/" + CacheFileNamePolicy.make(
            path: song.filePath,
            preferredExtension: song.fileFormat.rawValue
        )
        let wasManuallyPinned = await AudioCacheManager.shared.isManuallyPinned(path: relativePath)
        guard playID == id, !Task.isCancelled else { return true }
        undecodableCacheRefetches.claim(songID: song.id)
        plog("Undecodable cached audio for '\(song.title)' (\(failure)); deleting the cache copy and refetching once from source manuallyPinned=\(wasManuallyPinned)")
        // 先放掉这次播放对缓存文件的租约: 同一首重播不会走换歌时的收尾, 留着只读租约,
        // 重取时流式缓存就拿不到可写的那一份。
        sourceManager.finalizeStreamingSession(for: song)
        sourceManager.deleteAudioCache(for: song)
        // 删除会把离线下载记成「用户删掉的」, 那样「始终保持离线」的歌单不会再下。这次不是用户删的。
        try? AudioCacheManager.shared.downloadStore.allowDownloadAgain([relativePath])
        await play(song: song)
        guard wasManuallyPinned else { return true }
        if currentSong?.id == song.id, isPlaying {
            // 用户点过离线下载的歌, 重取成功后把离线副本也补回来。
            plog("Re-downloading offline copy of '\(song.title)' after discarding the undecodable one")
            sourceManager.downloadForOffline(song: song)
        } else {
            plog("Offline copy of '\(song.title)' was discarded and the refetch did not start; not re-downloading")
        }
        return true
    }

    func scheduleDecodedFinalBuffer(_ buffer: AVAudioPCMBuffer, playID id: UUID) async {
        finalBufferScheduledPlayID = id
        guard let advanceTicket = playbackAdvancePolicy.activeTicket else {
            plog("🛡️ final buffer scheduled without auto-advance eligibility")
            audioEngine.scheduleBuffer(buffer)
            return
        }
        guard shouldAttemptGapless(settings: playbackSettings.snapshot()),
              nextSongInQueue() != nil else {
            scheduleLastBuffer(buffer, playID: id, advanceTicket: advanceTicket)
            return
        }

        scheduleGaplessFinalBuffer(buffer, on: .primary, playID: id, advanceTicket: advanceTicket)
    }

    private func scheduleGaplessFinalBuffer(
        _ buffer: AVAudioPCMBuffer,
        on role: PlayerNodeRole,
        playID id: UUID,
        advanceTicket: PlaybackAdvanceTicket
    ) {
        let transition = GaplessTransitionState(
            queueGeneration: queueGeneration,
            advanceTicket: advanceTicket
        )
        transition.boundary = audioEngine.scheduleDecodedBuffer(
            buffer,
            on: role,
            completionCallbackType: .dataPlayedBack
        ) { [weak self, transition] _ in
            // .dataPlayedBack 在 playerNode.reset() / stopPlayback() 时也会
            // 同步 fire (任何 yield / 新 play / 主动切歌都会触发), id 是闭包
            // 捕获的旧 playID, 移到 guard 内才不会在 log 里产生误导事件。
            Task { @MainActor [weak self] in
                guard let self, self.playID == id else { return }
                if self.committedCrossfade?.playID == id {
                    // An exceptionally short incoming track can end during its own fade.
                    await self.handleTrackEnd(advanceTicket: advanceTicket, trigger: "crossfade-final")
                    return
                }
                plog("🔔 gapless boundary fired playID=\(id.uuidString.prefix(8))")
                await self.handleGaplessBoundary(transition: transition, playID: id)
            }
        }
        if role == .crossfade {
            committedCrossfade?.pendingGaplessBoundary = transition
        } else {
            transition.trailingSilence = audioEngine.primaryTrailingSilence()
            startGaplessPreparation(playID: id, transition: transition)
        }
    }

    /// Schedules the held final buffer on whichever physical node currently
    /// owns the crossfaded song. The callback remains valid across node swap
    /// because the logical play ID is assigned when the fade begins.
    func scheduleCrossfadeFinalBuffer(_ buffer: AVAudioPCMBuffer, playID id: UUID) {
        guard playID == id else { return }
        finalBufferScheduledPlayID = id
        guard let advanceTicket = playbackAdvancePolicy.activeTicket else {
            scheduleCrossfadeDecodedBuffer(buffer, playID: id)
            return
        }
        if shouldAttemptGapless(settings: playbackSettings.snapshot()), nextSongInQueue() != nil {
            let role: PlayerNodeRole = committedCrossfade?.playID == id ? .crossfade : .primary
            scheduleGaplessFinalBuffer(buffer, on: role, playID: id, advanceTicket: advanceTicket)
            return
        }
        let completion: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playID == id else { return }
                await self.handleTrackEnd(
                    advanceTicket: advanceTicket,
                    trigger: "crossfade-final"
                )
            }
        }
        scheduleCrossfadeDecodedBuffer(buffer, playID: id, completionHandler: completion)
    }

    func scheduleCrossfadeFinalBufferAsFailure(
        _ buffer: AVAudioPCMBuffer,
        playID id: UUID
    ) {
        guard playID == id else { return }
        guard let advanceTicket = playbackAdvancePolicy.activeTicket else {
            scheduleCrossfadeDecodedBuffer(buffer, playID: id)
            return
        }
        let completion: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playID == id else { return }
                await self.autoAdvanceAfterFailure(
                    advanceTicket: advanceTicket,
                    trigger: "crossfade-failure"
                )
            }
        }
        scheduleCrossfadeDecodedBuffer(buffer, playID: id, completionHandler: completion)
    }

    func shouldAttemptGapless(settings: PlaybackSettings) -> Bool {
        continuousTransitionPlan(settings: settings) != .restart
    }

    /// How the coming boundary joins the next song: queued on the running
    /// graph, through a prepared sample-rate handoff, or not continuously at
    /// all. `nextSourceSampleRate` replaces the library's rate once the
    /// resolved file has been inspected (`.some(nil)` means still unknown).
    func continuousTransitionPlan(
        settings: PlaybackSettings,
        nextSourceSampleRate: Double?? = nil
    ) -> ContinuousTransitionPlan {
        let next = nextSongInQueue()
        // 随机时连着放的两首(#335)照无缝接上: 没开无缝、开着淡入淡出时也一样,
        // 淡入淡出到这一首让开(见 `checkCrossfade`)。
        let joinsShuffleLink = nextJoinsCurrentAsShuffleLink(next) || nextPlaysAsMastered(next, settings: settings)
        let repeatsCurrentSong = repeatMode == .one
        let usesCrossfade = shouldUseCrossfade(settings)
        // 环境音单曲循环一律首尾直接接上,不看「无缝播放」「淡入淡出」开没开:雨声中间断一下就醒了。
        let loopsAmbientSeamlessly = AmbientSoundPlaybackPolicy.forcesSeamlessLoop(
            space: currentItemIsAmbient ? .ambient : nil,
            repeatMode: repeatMode
        )
        // 单曲循环不交叉混合自身；开着淡入淡出时也直接接上下一遍(高保真直通不做淡入淡出,开关开着也照样接上)。
        guard settings.gaplessEnabled || joinsShuffleLink || (repeatsCurrentSong && settings.crossfadeEnabled)
                || loopsAmbientSeamlessly,
              !usesCrossfade || joinsShuffleLink || repeatsCurrentSong else { return .restart }

        // Spoken word forces the effects graph (`outputMode(for:)`); a book
        // next to music on the bit-exact graph needs the graph rebuilt.
        if let next, outputMode(for: next) != outputMode(for: currentSong) {
            return .restart
        }
        if shouldBypassContinuousAudioTransition(for: next) {
            return .restart
        }
        switch activeDecoderKind {
        case .native, .ffmpeg, .httpStream, .cloudStream:
            break
        case .streaming, .assetReader:
            return .restart
        }
        guard let next else { return .seamless }

        let isHighFidelity = outputMode(for: next) == .highFidelity
        let currentIsDSD = currentSong.map { $0.audioQuality == .dsd } ?? false
        let nextIsDSD = next.audioQuality == .dsd
        let nextRate = nextSourceSampleRate ?? next.sampleRate.map(Double.init)
        let isSameAlbum = currentSong.map {
            ContinuousTransitionSampleRatePolicy.isSameAlbum(Self.albumKey($0), Self.albumKey(next))
        } ?? false
        return ContinuousTransitionSampleRatePolicy.plan(
            isHighFidelity: isHighFidelity,
            followsSourceSampleRate: isHighFidelity || settings.matchOutputSampleRate,
            involvesDSD: currentIsDSD || nextIsDSD,
            currentSourceSampleRate: currentSong?.sampleRate.map(Double.init),
            nextSourceSampleRate: nextRate,
            graphSampleRate: audioEngine.outputFormat?.sampleRate,
            nextHardwareSampleRate: nextRate.map {
                audioEngine.predictedHardwareSampleRate(afterRequesting: $0)
            },
            isSameAlbum: isSameAlbum,
            switchesWithinAlbum: settings.matchSampleRateWithinAlbum
        )
    }

    nonisolated static func albumKey(_ song: Song) -> ContinuousTransitionSampleRatePolicy.AlbumKey {
        ContinuousTransitionSampleRatePolicy.AlbumKey(
            albumID: song.albumID,
            albumTitle: song.albumTitle,
            albumArtist: song.albumArtistName ?? song.artistName
        )
    }

    func shouldBypassContinuousAudioTransition(for song: Song?) -> Bool {
        guard let song else { return false }
        // Apple Music 的歌由 MusicKit 出声, 本地引擎拿不到它的音频: 既不能提前
        // 解码接上, 也淡不进去。不拦的话淡入淡出到点会先去解析它的地址, 必然
        // 报 "Apple Music is not implemented yet" 后作废, 再照常在曲末交接。
        if song.sourceID == AppleMusicLibraryService.systemSourceID { return true }
        guard song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return false
        }
        // 走视频管线的不做 gapless 预取:独立 MV 一直是,有声内容的视频看播放页上的选择。
        return usesVideoPipeline(for: song)
    }

    /// Schedule the final buffer of a track with the appropriate completion callback
    /// for track-end detection, respecting gapless and crossfade settings.
    private func scheduleLastBuffer(
        _ buffer: AVAudioPCMBuffer,
        playID id: UUID,
        advanceTicket: PlaybackAdvanceTicket
    ) {
        plog("📍 scheduleLastBuffer for playID=\(id.uuidString.prefix(8)) frames=\(buffer.frameLength)")

        // Standard and crossfade modes both use completion callback for track-end detection
        audioEngine.scheduleBuffer(
            buffer,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playID == id else { return }
                plog("🔔 lastBuffer dataPlayedBack fired playID=\(id.uuidString.prefix(8))")
                // 只有**已提交**的淡入淡出才接管这个边界 —— 它会换掉 playID,
                // 所以上一行的 guard 已经把那种情况挡掉了。仅仅「触发过」的
                // 尝试不能吞掉曲末:它还可能解析失败、被换走或判成过期
                // (`crossfadeTriggered` 留在 true 时更是永远不会自己清掉),
                // 那样这一首播完就再没有任何人推进队列 —— 用户看到的就是
                // 「开了淡入淡出,歌播完直接停住,下一首不播」。
                if self.isCrossfading, self.committedCrossfade != nil { return }
                // 还在准备中的尝试已经赶不上这个边界了,撤掉它再按普通方式续播。
                if self.crossfadeAttemptID != nil || self.crossfadeTriggered {
                    plog("🎚️ Crossfade attempt abandoned at track end; advancing normally")
                    self.cancelCrossfadeAttempt()
                }
                await self.handleTrackEnd(
                    advanceTicket: advanceTicket,
                    trigger: "final-buffer"
                )
            }
        }
    }

    /// Schedule the last decoded buffer when the stream errored mid-way.
    /// Lets the buffered audio drain so the user still hears something, but
    /// fires `autoAdvanceAfterFailure` on completion instead of
    /// `handleTrackEnd` — so repeat-one stops on a broken song instead of
    /// looping it, and the play-count isn't bumped for an aborted track.
    private func scheduleLastBufferAsFailure(_ buffer: AVAudioPCMBuffer, playID id: UUID) {
        guard let advanceTicket = playbackAdvancePolicy.activeTicket else {
            audioEngine.scheduleBuffer(buffer)
            return
        }
        audioEngine.scheduleBuffer(
            buffer,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playID == id else { return }
                await self.autoAdvanceAfterFailure(
                    advanceTicket: advanceTicket,
                    trigger: "final-buffer-failure"
                )
            }
        }
    }

    func cancelGaplessTasks() {
        cancelGaplessPreparation()
        gaplessFollowupTask?.cancel()
        gaplessFollowupTask = nil
    }

    /// Cancels only the successor preparation. A loop that already put part of
    /// the successor behind the current track's final buffer is marked stale:
    /// the boundary must then fall back to a normal advance instead of
    /// activating a track nobody keeps feeding. A sample-rate handoff that is
    /// still waiting in memory has put nothing on the node, so it is simply
    /// dropped and the boundary may prepare again or advance normally.
    func cancelGaplessPreparation() {
        gaplessPreparationTask?.cancel()
        gaplessPreparationTask = nil
        sampleRateHandoffWatchTask?.cancel()
        sampleRateHandoffWatchTask = nil
        guard let transition = gaplessPreparationTransition else { return }
        gaplessPreparationTransition = nil
        if let handoff = transition.prepared?.sampleRateHandoff, !handoff.isActivated {
            handoff.cancel()
            transition.prepared = nil
            transition.bufferGate = nil
            return
        }
        if GaplessSuccessorDiscardPolicy.marksPreparationStale(
            hasScheduledBuffers: transition.prepared?.hasScheduledBuffers ?? false,
            isFullyScheduled: transition.isFullyScheduled
        ) {
            transition.shouldCancelPreparation = true
        }
    }

    /// A source became reachable or unreachable. Verdicts are published while
    /// playback code is mid-flight (URL resolution produces one), so the
    /// successor is re-planned on the next turn and only when it really moved.
    func playbackSourceAvailabilityDidChange() {
        guard !isSuccessorReplanScheduled else { return }
        isSuccessorReplanScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSuccessorReplanScheduled = false
            // A paused player has nothing prepared worth replacing, and
            // prefetching for it would start transfers nobody asked for. The
            // boundary check still rejects a stale successor after resuming.
            guard self.isPlaybackActuallyActive,
                  self.currentSong != nil,
                  !self.queueEntries.isEmpty,
                  !self.isLiveRadio,
                  !(self.isAppleMusicMode && !self.isPrimuseManagingAppleMusicQueue),
                  self.nextQueueEntryInQueue()?.id != self.plannedSuccessorEntryID else { return }
            plog("🔀 Source availability moved the queue successor; re-planning")
            self.cancelPreparedQueueSuccessor()
            self.prefetchNextSong()
        }
    }

    /// Traversal-only changes must discard the prepared successor without
    /// invalidating the current track's completion ticket or rebuilding its
    /// decoder. A loop that a gapless boundary promoted to the current track's
    /// decoder keeps running; only the successor is dropped and, where it can
    /// be, prepared again from the freshly rebuilt shuffle order.
    private func cancelPreparedQueueSuccessor() {
        discardPreparedSuccessorForTraversalChange()
        cancelCrossfadeAttempt(finishingCommittedTransition: true)
    }

    /// A changed immediate successor makes any in-flight gapless/crossfade
    /// preparation stale. Advance only the traversal generation: the current
    /// decoder and its automatic-advance ticket remain authoritative until the
    /// track reaches its natural boundary. A committed crossfade already owns
    /// the newly-current song, so reordering the rows after it must not shorten
    /// that audible transition.
    func invalidatePreparedQueueSuccessor() {
        queueGeneration += 1
        cancelGaplessTasks()
        let hasCommittedCurrentCrossfade = committedCrossfade.map {
            crossfadeAttemptID == $0.attemptID && playID == $0.playID
        } ?? false
        if !hasCommittedCurrentCrossfade {
            cancelCrossfadeAttempt()
        }
    }

    func pause(caller: String = #fileID, callerLine: Int = #line) {
        // 诊断:日志里只有 pause-or-stop 时分不清是用户点的、遥控键还是程序自己停的。
        plog("⏸️ pause() FROM=\((caller as NSString).lastPathComponent):\(callerLine) playing=\(isPlaying) loading=\(isLoading)")
        // A paused audiobook is the most common way to leave one, so the
        // position is written through before any route-specific early return.
        flushSpokenWordPosition()
        // Record this before route-specific early returns so Apple Music,
        // radio, casting and MV all cancel a pending interruption resume.
        let wasPendingMusicVideo = pendingMusicVideoPlayID == playID
        let wasSeekingMusicVideo = hasMusicVideoSeekActivityEvidence
        #if os(macOS)
        let wasConfiguringOutput = outputPipelineConfiguration.map { $0.playID == playID } ?? false
        #else
        let wasConfiguringOutput = false
        #endif
        registerPauseOrStopIntent()
        if isLiveRadio {
            playID = UUID()
            stopRadioTransport(clearSelection: false)
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        let appleMusic = AppServices.shared.appleMusic
        if isAppleMusicMode
            || activeAppleMusicRequestID != nil
            || appleMusic.activePlaybackRequestID != nil {
            isPlaying = false
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        if isCastingMode {
            setCastingPlayback(shouldPlay: false)
            return
        }
        if isSystemMediaPlaybackActive || wasPendingMusicVideo {
            if isSystemMediaPlaybackActive {
                if !wasSeekingMusicVideo {
                    syncPlaybackProgressFromEngine()
                }
                if isSystemAudioPlaybackActive {
                    systemAudioStartupWatchdog?.cancel()
                    systemAudioStartupWatchdog = nil
                }
                activeSystemMediaPlayer?.pause()
            } else {
                hasPreparedLocalPlayback = false
                needsPlaybackRecovery = false
                pendingRecoveryTime = currentTime
            }
            // AVPlayer pause only stops presentation. The parallel full-file
            // MV cache task otherwise keeps downloading hundreds of MB while
            // the UI visibly says playback is paused. Preserve its .partial
            // file for a later resume/replay, but release network and battery
            // immediately.
            sourceManager?.cancelMusicVideoDownloads(keeping: nil)
            isLoading = false
            isPlaying = false
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        if abandonInFlightLocalStartForPause() {
            checkpointStreamedBytesForPossibleTermination()
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        // Align the engine's primary node with currentSong before capturing
        // the pause position during an already-committed fade.
        stopTimeUpdater()
        syncPlaybackProgressFromEngine()
        cancelCrossfadeAttempt(
            finishingCommittedTransition: true,
            completionMode: .preserveCachedProgress
        )
        // Paused while waiting on the network for more audio: the node holds
        // nothing to resume, so that pause also goes back through a rebuild.
        let recoveryWasArmed = needsPlaybackRecovery || wasConfiguringOutput
            || remotePlaybackBufferingStartedAt != nil
        pendingRecoveryTime = currentTime
        needsPlaybackRecovery = (needsPlaybackRecovery || hasPreparedLocalPlayback || wasConfiguringOutput)
            && currentSong != nil && !isAtTrackEnd
        if needsPlaybackRecovery, hasPreparedLocalPlayback,
           let song = currentSong, let id = playID {
            pausedLocalPipeline = PausedLocalPipeline(
                playID: id,
                itemID: song.id,
                pausedAt: ProcessInfo.processInfo.systemUptime,
                recoveryWasArmed: recoveryWasArmed,
                disturbanceGeneration: transportDisturbanceGeneration
            )
            schedulePausedPipelineExpiration(for: id)
        } else {
            pausedLocalPipeline = nil
            cancelPausedPipelineExpiration()
        }
        audioEngine.pauseWithFade()
        isPlaying = false
        checkpointStreamedBytesForPossibleTermination()
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    private func schedulePausedPipelineExpiration(for expectedPlayID: UUID) {
        cancelPausedPipelineExpiration()
        pausedPipelineExpirationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(PausedPipelineResumePolicy.maximumPauseDuration))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.pausedPipelineExpirationTask = nil
            guard !self.isPlaying, !self.isLoading,
                  self.pausedLocalPipeline?.playID == expectedPlayID else { return }
            self.releasePausedPipelineIfIdle()
        }
    }

    func cancelPausedPipelineExpiration() {
        pausedPipelineExpirationTask?.cancel()
        pausedPipelineExpirationTask = nil
    }

    /// Releases a paused local decoder, queued Hi-Res PCM buffers, gapless
    /// preload buffers, and the idle `AVAudioEngine` graph while preserving the
    /// exact recovery timestamp so pressing Play later seamlessly rebuilds.
    func releasePausedPipelineIfIdle() {
        cancelPausedPipelineExpiration()
        guard !isPlaying, !isLoading else { return }
        // 只放本机引擎这条管线: Apple Music、投放、系统播放器(MV/视频)各有自己的续播路径,
        // 改 playID、标成要按本机恢复会把它们带偏。
        guard !isAppleMusicMode, !isCastingMode, !isSystemMediaPlaybackActive else { return }
        let hasLiveResources = pausedLocalPipeline != nil
            || decodingTask != nil
            || hasPreparedLocalPlayback
            || audioEngine.isSetUp
        guard hasLiveResources else { return }
        let resumeTime = currentTime
        playID = UUID()
        decodingTask?.cancel()
        decodingTask = nil
        pausedLocalPipeline = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        audioEngine.stopPlayback()
        audioEngine.releaseIdleGraphIfStopped()
        hasPreparedLocalPlayback = false
        currentTime = resumeTime
        pendingRecoveryTime = resumeTime
        needsPlaybackRecovery = currentSong != nil && !isAtTrackEnd
    }

    private func canResumePausedPipelineInPlace(song: Song) -> Bool {
        guard let paused = pausedLocalPipeline else { return false }
        let pausedFor = ProcessInfo.processInfo.systemUptime - paused.pausedAt
        return PausedPipelineResumePolicy.canResumeInPlace(.init(
            pipelineIsUnchanged: paused.playID == playID
                && paused.itemID == song.id
                && paused.disturbanceGeneration == transportDisturbanceGeneration
                && !interruptionResumePolicy.isAwaitingInterruptionEnd
                && !pendingRecoveryIsColdSessionRestore,
            recoveryWasArmedBeforePause: paused.recoveryWasArmed,
            pausedFor: pausedFor,
            hasPreparedAudio: hasPreparedLocalPlayback,
            isAtTrackEnd: isAtTrackEnd,
            isLoading: isLoading,
            isTransitioning: isCrossfading,
            outputGraphNeedsRebuild: audioEngine.hardwareConfigurationRequiresGraphRebuild,
            finalBufferAlreadyScheduled: finalBufferScheduledPlayID == playID,
            decoderIsAlive: decodingTask != nil
                && activeDecodedBufferGatePlayID == playID
        ))
    }

    /// Pause pressed while a local start or rebuild is still loading. The pause
    /// retired the ticket that start needs, so letting it run on only spends
    /// the wait on audio that is then refused, with the spinner up and Play
    /// doing nothing until it finishes. Stop it here; Play starts again from
    /// the same place, reusing whatever bytes it already fetched.
    private func abandonInFlightLocalStartForPause() -> Bool {
        guard isLoading,
              let song = currentSong,
              !isAtTrackEnd,
              // A bounded full-download start owns its own transfer and
              // retirement; seeking is refused until it settles.
              activeStreamingDownloadPreparation == nil else { return false }
        let wasRebuilding = seekTask != nil
        let resumeTime = currentTime
        playID = UUID()
        seekTask?.cancel()
        seekTask = nil
        decodingTask?.cancel()
        decodingTask = nil
        pendingLocalSeek = nil
        seekAwaitingFirstBufferPlayID = nil
        seekOutputRebuildPendingPlayID = nil
        pausedLocalPipeline = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        stopTimeUpdater()
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        isLoading = false
        isPlaying = false
        currentTime = resumeTime
        pendingRecoveryTime = resumeTime
        // A rebuild resumes from its target. A start stopped halfway begins
        // again as a start, which also restores an audiobook's saved place.
        needsPlaybackRecovery = wasRebuilding
        plog("⏸️ Pause stopped the loading \(wasRebuilding ? "rebuild" : "start") of '\(song.title)' at \(String(format: "%.1f", resumeTime))s")
        return true
    }

    /// iOS may end the app while it sits paused or in the background. Record the
    /// stream bytes already on disk as trusted, so a relaunch resumes from them
    /// instead of downloading them again.
    func checkpointStreamedBytesForPossibleTermination() {
        Task.detached(priority: .utility) {
            CloudPlaybackSource.checkpointActiveSessionsAsSeeds()
        }
    }

    func resume() {
        resumeCurrentPlayback(registeringUserIntent: true)
    }

    private func resumeCurrentPlayback(registeringUserIntent: Bool) {
        // Play is idempotent while the existing Range request is refilling.
        // Restarting an empty node would advance its clock through silence.
        guard !isRemotePlaybackBuffering else { return }
        // Repeated Play while the same MV request is still resolving is an
        // idempotent no-op. Clearing its pending token here would strand the
        // visible item in loading state with no resolver left to finish it.
        if registeringUserIntent,
           isLoading,
           pendingMusicVideoPlayID == playID {
            return
        }
        if registeringUserIntent {
            registerPlayIntent()
        }
        cancelPausedPipelineExpiration()
        if isLiveRadio {
            guard let station = currentRadioStation else { return }
            let stations = radioStationOrder
            let resumeGeneration = playbackAdvancePolicy.generation
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackAdvancePolicy.generation == resumeGeneration,
                      self.interruptionResumePolicy.playbackIsIntended,
                      self.currentRadioStation?.id == station.id else { return }
                await self.play(station: station, within: stations)
            }
            return
        }
        if isAppleMusicMode {
            guard let song = currentSong else { return }
            let appleMusic = AppServices.shared.appleMusic
            if let requestID = appleMusic.activePlaybackRequestID,
               appleMusic.playbackPhase(for: requestID) == .started {
                _ = appleMusic.resumeAppleMusic()
            } else {
                // A restored item or a failed/pending request has no resumable
                // MusicKit generation. Recreate playback first, then apply the
                // saved position when the mirror reports that it started.
                pendingAppleMusicRestoredPosition = (song.id, currentTime)
                let resumeGeneration = playbackAdvancePolicy.generation
                Task { @MainActor [weak self] in
                    guard let self,
                          self.playbackAdvancePolicy.generation == resumeGeneration,
                          self.interruptionResumePolicy.playbackIsIntended,
                          self.currentSong?.id == song.id else { return }
                    await self.play(song: song, caller: "RestoredAppleMusic")
                }
            }
            return
        }
        if isCastingMode {
            setCastingPlayback(shouldPlay: true)
            return
        }
        // 停着时拖了进度、新位置还在加载:这时按播放,让这次加载载完直接接着放。
        // 否则它载完仍是停着的,这一下播放等于没按。
        if isLoading,
           seekTask != nil,
           let pending = pendingLocalSeek,
           pending.playID == playID,
           !pending.startsPlayback {
            seek(
                to: currentTime,
                startPlaying: true,
                isRecovery: pending.isRecovery || needsPlaybackRecovery
            )
            return
        }
        guard !isLoading, let song = currentSong else { return }
        // 有声内容的视频不看 MV 开关,走下面那一支。
        if isMusicVideoModeEnabled, embeddedKaraokeFile == nil,
           canPlayMusicVideo,
           !(currentItemIsSpokenWord && (song.isStandaloneMusicVideo || PodcastPlaybackSong.isVideoEpisode(song))),
           !isSystemMediaPlaybackActive {
            let resumeTime = currentTime
            let resumeGeneration = playbackAdvancePolicy.generation
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackAdvancePolicy.generation == resumeGeneration,
                      self.interruptionResumePolicy.playbackIsIntended,
                      self.currentSong?.id == song.id else { return }
                await self.play(song: song)
                if resumeTime > 0 {
                    await self.waitForPlaybackPipelineSettled()
                    guard self.interruptionResumePolicy.playbackIsIntended,
                          self.currentSong?.id == song.id else { return }
                    self.seek(to: resumeTime, startPlaying: true)
                }
            }
            return
        }
        // 有声内容要放画面、手上却是音频管线(停着时切到了放画面、冷启动恢复出来的):
        // 换成视频管线从这里接着,和音频那边一样先按停了多久往回退。
        if currentItemIsSpokenWord,
           offersSpokenWordVideoToggle,
           usesVideoPipeline(for: song),
           !isMusicVideoPlaybackActive {
            var position = needsPlaybackRecovery ? pendingRecoveryTime : currentTime
            if !isPlaying,
               let rewind = spokenWordSmartRewindTarget(for: song, from: position, seeksInPlace: false) {
                position = rewind
            }
            refreshServerSpokenWordState(for: song, resuming: true, resumingFrom: position)
            let resumeGeneration = playbackAdvancePolicy.generation
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackAdvancePolicy.generation == resumeGeneration,
                      self.interruptionResumePolicy.playbackIsIntended,
                      self.currentSong?.id == song.id else { return }
                await self.replayCurrentSpokenWordItem(at: position)
            }
            return
        }
        if isSystemMediaPlaybackActive {
            // 走系统播放器(视频/音频播客)的有声内容停得久了,同样往回退一点再接着放(#363)。
            if currentItemIsSpokenWord, !isPlaying {
                let rewind = spokenWordSmartRewindTarget(for: song, from: currentTime, seeksInPlace: true)
                refreshServerSpokenWordState(for: song, resuming: true, resumingFrom: rewind)
                if let rewind {
                    seek(to: rewind, startPlaying: true)
                    return
                }
            }
            _ = beginAutomaticAdvanceTransport(
                itemID: song.id,
                reason: registeringUserIntent ? "music-video-manual-resume" : "music-video-system-resume"
            )
            guard let player = activeSystemMediaPlayer, let id = playID else { return }
            configureMusicVideoObservers(for: player, playID: id)
            _ = AudioSessionManager.shared.activatePlaybackSession()
            player.play()
            if isSystemAudioPlaybackActive, !systemAudioPlaybackDidStart {
                isLoading = true
                isPlaying = false
                armSystemAudioStartupWatchdog(player: player, playID: id)
            } else {
                isLoading = false
                isPlaying = true
                clearPendingPlaybackRecovery()
            }
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }
        var resumeAction = LocalPlaybackResumePolicy.action(
            isAtTrackEnd: isAtTrackEnd,
            needsRecovery: needsPlaybackRecovery,
            hasPreparedAudio: hasPreparedLocalPlayback
        )
        // 只是暂停过、管线原样还在(取下耳机又戴上前没换输出、没被打断):直接接着放,
        // 不再整套重建 —— 网盘那种源重建要重新取地址、等首块,转圈就出在这里。
        var resumesPausedPipelineInPlace = false
        if resumeAction == .recoverFromInterruption,
           canResumePausedPipelineInPlace(song: song) {
            resumeAction = .resumePreparedAudio
            resumesPausedPipelineInPlace = true
        }
        pausedLocalPipeline = nil
        // 智能回退(#363):有声内容停得久,从往回退一点的地方接着放。先定下落点,
        // 服务端进度的锚点记的是退过之后的位置。
        // 从头重建这一首的(播完重放、出错重试)按续播位置开,不在这里退。
        var spokenWordRewindTarget: TimeInterval?
        if currentItemIsSpokenWord, !isPlaying {
            if resumeAction != .restartCurrentSong {
                spokenWordRewindTarget = spokenWordSmartRewindTarget(
                    for: song,
                    from: resumeAction == .recoverFromInterruption ? pendingRecoveryTime : currentTime,
                    seeksInPlace: resumeAction == .resumePreparedAudio
                )
            }
            refreshServerSpokenWordState(for: song, resuming: true, resumingFrom: spokenWordRewindTarget)
        }
        switch resumeAction {
        case .restartCurrentSong:
            // Track-end replay and retries after URL/authentication failure both
            // need a fresh resolve/decode pipeline; an empty player node cannot
            // be resumed.
            isAtTrackEnd = false
            let resumeGeneration = playbackAdvancePolicy.generation
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackAdvancePolicy.generation == resumeGeneration,
                      self.interruptionResumePolicy.playbackIsIntended,
                      self.currentSong?.id == song.id else { return }
                await self.play(song: song)
            }
            return
        case .recoverFromInterruption:
            seek(
                to: spokenWordRewindTarget ?? pendingRecoveryTime,
                startPlaying: true,
                isRecovery: true,
                isColdSessionRestore: pendingRecoveryIsColdSessionRestore
            )
            return
        case .resumePreparedAudio:
            if resumesPausedPipelineInPlace {
                // The pause retired this pipeline's ticket. Its last buffer has
                // not been scheduled yet, and that scheduling reads the active
                // ticket, so a fresh one covers how this song ends.
                _ = beginAutomaticAdvanceTransport(itemID: song.id, reason: "resume-paused-pipeline")
                clearPendingPlaybackRecovery()
                plog("▶️ Resuming the paused pipeline in place playID=\(playID?.uuidString.prefix(8) ?? "nil") at \(String(format: "%.1f", currentTime))s")
            }
            let preparedTicket = playbackAdvancePolicy.activeTicket
            guard preparedTicket?.itemID == song.id,
                  preparedTicket == localPipelineAdvanceTicket else {
                // The buffers may still be playable, but their terminal
                // callbacks belong to an invalidated ticket. Rebuild rather
                // than minting a ticket those callbacks never captured.
                seek(to: spokenWordRewindTarget ?? currentTime, startPlaying: true, isRecovery: true)
                return
            }
            if let spokenWordRewindTarget {
                // 备好的缓冲停在原处;往回退要从退到的位置重建一次。
                seek(to: spokenWordRewindTarget, startPlaying: true, isRecovery: true)
                return
            }
        }
        _ = AudioSessionManager.shared.activatePlaybackSession()
        let didResume = audioEngine.resumeWithFade()
        if !didResume, resumesPausedPipelineInPlace {
            // The graph would not restart as it was; rebuild like any other
            // recovery instead of reporting a decode error.
            plog("⚠️ Paused pipeline did not restart; rebuilding at \(String(format: "%.1f", currentTime))s")
            seek(to: currentTime, startPlaying: true, isRecovery: true)
            return
        }
        isPlaying = didResume
        if didResume {
            syncPlaybackProgressFromEngine()
            startTimeUpdater()
        } else {
            stopTimeUpdater()
            showPlaybackError(String(localized: "playback_error_decode"))
        }
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    /// What a local pause left in place, so a quick Play can start the same
    /// pipeline again instead of rebuilding it (`PausedPipelineResumePolicy`).
    struct PausedLocalPipeline {
        let playID: UUID
        let itemID: String
        let pausedAt: TimeInterval
        let recoveryWasArmed: Bool
        let disturbanceGeneration: UInt64
    }
}
