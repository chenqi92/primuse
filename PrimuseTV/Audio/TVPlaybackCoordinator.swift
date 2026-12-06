#if os(tvOS)
import Foundation
import Observation
import PrimuseKit
import UIKit
import UniformTypeIdentifiers

@MainActor
private final class TVScopedBackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    init(enabled: Bool, name: String) {
        guard enabled else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }
    func end() {
        guard identifier != .invalid else { return }
        let active = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(active)
    }
}

/// 播放受阻的可展示原因(在正在播放页提示用户)。
enum TVPlaybackIssue: Equatable {
    case unsupported(String)         // 源类型在 tvOS 不支持(展示名)
    case missingCredential(String)   // 缺凭据(源名)
    case needsTwoFactor(String)      // 需要验证的源 ID
    case failed(String)

    var message: String {
        switch self {
        case .unsupported(let name):
            return PMString("ext.tv.playback.unsupported", name)
        case .missingCredential(let name):
            return PMString("ext.tv.playback.missingCredential", name)
        case .needsTwoFactor: return PMString("ext.tv.source.error.needs2FA")
        case .failed(let msg): return msg
        }
    }
}

/// 电台的 `.pls` / `.m3u` 包装地址只有公网明文 http 这一条路、而用户没有允许(拒绝或没回答)时抛出,
/// 好给出专门的提示,不再笼统地说「无法构造播放地址」。
private enum TVRadioPlaylistError: Error, Equatable {
    case cleartextNotFetched
}

/// 一次拆包装里各个候选地址的结果,决定「取不到」能不能归给明文限制:明文地址确实被拒过,
/// 且没有出现下面两种换成明文也一样播不了的情况时才归给它 —— https 的写法已经取到清单、
/// 只是清单里拆不出可播地址;设备没联网或主机解析不了。这两种说成「明文」会把人指错方向。
private actor TVRadioPlaylistAttempts {
    private var refusedCleartext = false
    private var failedRegardlessOfScheme = false

    var blamesCleartext: Bool { refusedCleartext && !failedRegardlessOfScheme }

    /// 前面的写法已经取到清单或已知没联网时,再为明文地址弹询问也换不来能播的地址,不问。
    var cleartextCouldHelp: Bool { !failedRegardlessOfScheme }

    func noteFetched() {
        failedRegardlessOfScheme = true
    }

    func noteFailure(_ error: Error) {
        if error as? TVRadioPlaylistError == .cleartextNotFetched {
            refusedCleartext = true
        } else if let urlError = error as? URLError, Self.isOffline(urlError.code) {
            failedRegardlessOfScheme = true
        }
    }

    private static func isOffline(_ code: URLError.Code) -> Bool {
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
             .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
}

/// 公网明文 http 的清单地址在电视上问一次:借 TVRoot 已经挂着的明文确认框
/// (`TVServerCertificateTrustStore`,文案换成电台清单那一句),最多等 60 秒。超时或这次起播被取消
/// 都按拒绝收场,并把还挂着的询问撤掉,免得用户回来面对一个已经没人等的框。
/// 同意后主机也记进 `SSLTrustStore` 的明文许可 —— 电视上音乐源的连接器用的就是这一份,
/// 清单取数(`TrustedHTTPTransport`)也只认它,之后同一主机端口不再问。
@MainActor
private final class TVRadioPlaylistCleartextConsent {
    private static let timeout: Duration = .seconds(60)

    private let endpoint: String
    private var continuation: CheckedContinuation<Bool, Never>?
    private var outcome: Bool?
    private var timeoutTask: Task<Void, Never>?
    private var promptTask: Task<Void, Never>?

    private init(endpoint: String) {
        self.endpoint = endpoint
    }

    /// `endpoint` 是 `TrustedHTTPTransport.trustTarget(for:)` 给出的「协议 + 主机 + 端口」键,
    /// 两份许可名单用的是同一种键。
    static func request(endpoint: String) async -> Bool {
        let consent = TVRadioPlaylistCleartextConsent(endpoint: endpoint)
        guard await consent.wait() else { return false }
        SSLTrustStore.shared.allowInsecureHTTP(domain: endpoint)
        return SSLTrustStore.shared.allowsInsecureHTTP(domain: endpoint)
    }

    private func wait() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard outcome == nil, !Task.isCancelled else {
                    outcome = false
                    continuation.resume(returning: false)
                    return
                }
                self.continuation = continuation
                let endpoint = endpoint
                promptTask = Task { @MainActor [weak self] in
                    let approved = await TVServerCertificateTrustStore.shared.requestInsecureHTTPTrust(
                        endpoint: endpoint,
                        purpose: .radioPlaylist
                    )
                    self?.finish(approved, withdrawing: false)
                }
                timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: Self.timeout)
                    } catch {
                        return
                    }
                    self?.finish(false, withdrawing: true)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(false, withdrawing: true)
            }
        }
    }

    private func finish(_ approved: Bool, withdrawing: Bool) {
        guard outcome == nil else { return }
        outcome = approved
        timeoutTask?.cancel()
        timeoutTask = nil
        // The prompt task owns one waiter. Cancelling it must not dismiss
        // another playback request that happens to use the same endpoint.
        if withdrawing { promptTask?.cancel() }
        promptTask = nil
        continuation?.resume(returning: approved)
        continuation = nil
    }
}

/// 取电台的 `.pls` / `.m3u` 包装清单。`RadioImportParser.wrapperFetchURLs` 先给出 https 的写法;
/// 公网明文 http 的清单要这台设备放行过该主机(`SSLTrustStore` 的明文许可)才取,没放行过就当场问一次
/// (`TVRadioPlaylistCleartextConsent`),用户没同意则抛 `cleartextNotFetched`。
/// 直接的 http 流地址不经过这里,照常能播。
private enum TVRadioPlaylistFetcher {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 40
        return URLSession(configuration: configuration)
    }()

    /// 公网明文 http 且还没放行过的地址先问用户;`asksForCleartext` 为 false(问了也没用)时直接不取。
    /// 许可一旦记下,`TrustedHTTPTransport` 就不会再弹它自己的那一套询问。
    private static func ensureCleartextAllowed(for url: URL, asksForCleartext: Bool) async throws {
        guard TrustedHTTPTransport.requiresPlainSocket(for: url) else { return }
        guard let target = TrustedHTTPTransport.trustTarget(for: url) else {
            throw TVRadioPlaylistError.cleartextNotFetched
        }
        if SSLTrustStore.allowsInsecureHTTPHostSync(domain: target) { return }
        guard asksForCleartext,
              await TVRadioPlaylistCleartextConsent.request(endpoint: target) else {
            try Task.checkCancellation()
            throw TVRadioPlaylistError.cleartextNotFetched
        }
    }

    static func text(at urlString: String, asksForCleartext: Bool) async throws -> String {
        guard let url = URL(string: urlString) else { throw StreamResolveError.cannotBuildURL }
        try await ensureCleartextAllowed(for: url, asksForCleartext: asksForCleartext)
        let (data, response) = try await TrustedHTTPTransport.data(
            for: URLRequest(url: url),
            session: session,
            maxBytes: RadioPlaylistText.maximumBytes
        )
        guard (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? true,
              let text = RadioPlaylistText.decode(data) else {
            throw StreamResolveError.cannotBuildURL
        }
        return text
    }
}

private final class TVDecodedDownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: @Sendable (Double) -> Void
    private var lastPercentage = -1

    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        let percentage = Int(fraction * 100)
        guard percentage != lastPercentage else { return }
        lastPercentage = percentage
        progress(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let redirectCount = Int(task.taskDescription ?? "0") ?? 0
        guard redirectCount < BaiduPanStreamResolver.maximumRedirects,
              let current = task.currentRequest ?? task.originalRequest else {
            completionHandler(nil); return
        }
        let next = current.value(forHTTPHeaderField: "User-Agent") == BaiduPanStreamResolver.userAgent
            ? BaiduPanStreamResolver.redirectedRequest(from: current, response: response, newRequest: request)
            : HTTPMediaRedirectRequestPolicy.redirectedRequest(from: current, response: response)
        guard let next else { completionHandler(nil); return }
        task.taskDescription = String(redirectCount + 1)
        completionHandler(next)
    }
}

private enum TVDecodedDownloadError: Error, LocalizedError, Sendable {
    case invalidContentLength(Int64)
    case incomplete(expected: Int64, actual: Int64)
    case oversizedChunk(requested: Int64, actual: Int)
    case insufficientStorage(required: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .invalidContentLength(let length):
            return PMString("ext.tv.error.invalidContentLength", String(length))
        case .incomplete(let expected, let actual):
            return PMString(
                "ext.tv.error.incompleteDownload",
                String(expected),
                String(actual)
            )
        case .oversizedChunk(let requested, let actual):
            return PMString(
                "ext.tv.error.oversizedChunk",
                String(actual),
                String(requested)
            )
        case .insufficientStorage(let required, let available):
            return PMString("local_import_insufficient_space", required, available)
        }
    }
}

/// Keeps protocol-reader writes off the main actor. `TVPlaybackCoordinator`
/// owns UI state, but multi-gigabyte decoder downloads must not perform every
/// synchronous `FileHandle.write` on the UI executor.
private actor TVDecodedFileWriter {
    private let handle: FileHandle
    private var isClosed = false

    init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ data: Data) throws {
        guard !isClosed else { throw CocoaError(.fileWriteUnknown) }
        try handle.write(contentsOf: data)
    }

    func close() throws {
        guard !isClosed else { return }
        isClosed = true
        try handle.close()
    }
}

enum TVLyricsLoadingStrategy: Equatable, Sendable {
    case fnMusicService
    case subsonicServer
    case daoLiYuService
    case songloftService
    case synologyAudioStationService
    case mediaServer
    /// Audiobookshelf 音频旁边同名的外部文字稿(#461)。
    case audiobookshelfService
    case sourceFile
}

enum TVLyricsLoadingPolicy {
    static func strategy(for sourceType: MusicSourceType) -> TVLyricsLoadingStrategy {
        if sourceType == .fnMusic { return .fnMusicService }
        if sourceType.isSubsonicFamily { return .subsonicServer }
        if sourceType == .daoliyu { return .daoLiYuService }
        if sourceType == .songloft { return .songloftService }
        if sourceType == .synologyAudioStation { return .synologyAudioStationService }
        if [.jellyfin, .emby, .plex].contains(sourceType) { return .mediaServer }
        if sourceType == .audiobookshelf { return .audiobookshelfService }
        return .sourceFile
    }
}

/// 串起 TVStore(持有真实 Song/MusicSource)↔ StreamResolver ↔ TVAudioEngine。
/// 把真实歌曲解析成网络流 URL 并交给 AVPlayer;解析失败转成可展示的 TVPlaybackIssue。
@MainActor
final class TVPlaybackCoordinator {
    private weak var store: TVStore?
    private let engine: TVAudioEngine
    private var replayGainTask: Task<Void, Never>?
    private var replayGainSelection: (Song, UUID)?
    private var replayGainToken = UUID()
    private var replayGainSnapshot: (requestID: UUID, value: ReplayGainPlaybackSnapshot)?
    private var replayGainAnalysisIdentity: String?
    private let publishesPresentation: Bool
    private var preparationIssue: TVPlaybackIssue?
    private var playbackIssue: TVPlaybackIssue? {
        get { publishesPresentation ? store?.playbackIssue : preparationIssue }
        set {
            if publishesPresentation { store?.playbackIssue = newValue }
            else { preparationIssue = newValue }
        }
    }
    /// Apple Music 的系统播放器。只有真正播到 Apple Music 曲目时才会被用到,
    /// 持有它本身不申请授权、也不碰音频会话。
    private lazy var appleMusicPlayer = TVAppleMusicPlayer()
    /// 目录单曲后面续上相似歌曲的那一趟(见 `TVAppleMusicPlayer.appendSimilarCatalogSongs`)。
    private var appleMusicContinuationTask: Task<Void, Never>?
    private let registry = StreamResolverRegistry.shared
    private var lyricsTask: Task<Void, Never>?
    private var wordLyricsDiscovery: PlaybackWordLyricsDiscovery?
    /// 最近一次为 CUE 分轨找歌词列过的目录。一张专辑接着往下放,每一轨都
    /// 复用这一次列目录和整理出的曲目表,不再重复访问源。
    private var cueTrackLyricsDirectory: CueTrackLyricsDirectory?
    /// 最近一次为挑歌词文件、确认歌词文件还在而列过的目录;同一张专辑接着放时复用。
    private var lyricsDirectoryListing: LyricsDirectoryListing?
    /// 这次运行里缓存命中后已经到源里核对过歌词文件的歌,每首只核对一次。
    // crash-pattern: allow song-id-collection-property 仅记录本次会话实际播放并核对过歌词的歌曲 ID
    private var sourceLyricsRecheckedSongIDs: Set<String> = []
    private let serverLyricsRefresh = LyricsSourceRefreshCoordinator()
    /// 比时间轴时最多读这么多份歌词文件。
    private static let maximumComparedLyricsDocuments = 6
    /// 歌词文件读取上限:更大的不是正常的歌词文件,不读。
    private static let maximumLyricsDocumentBytes = 512 * 1_024
    private var karaokeLyricsSource: (song: Song, playingID: String)?
    /// 服务端按 UTF-8 解坏了的 GBK / Big5 歌词(`LossyDecodedLyricsRepair`): 先不显示,
    /// 等在线兜底取到歌词后拿来逐行验证还原。
    private var lossilyDecodedServerLyrics: (songID: String, lines: [LyricLine])?
    private var playbackMetadataTask: Task<Void, Never>?
    private var playbackMetadataTaskIdentity: PlaybackMetadataIdentity?
    private var playbackMetadataTaskToken: UUID?
    private var playbackMetadataSelectionIdentity: PlaybackMetadataIdentity?
    private var playbackMetadataFailureCounts: [PlaybackMetadataIdentity: Int] = [:]
    /// The next song's stream, resolved while the current song plays (see `PreparedStream`).
    private var preparedStream: PreparedStream?
    /// 这一次起播失败是因为云盘本月下载流量用完(见 `resolveFailureIssue`),电视端据此跳过这个来源的歌。
    struct DownloadQuotaFailure: Equatable {
        let requestID: UUID
        let sourceID: String
        let serviceName: String
        let message: String
    }
    private(set) var downloadQuotaFailure: DownloadQuotaFailure?

    private struct PlaybackMetadataIdentity: Hashable, Sendable {
        let songID: String
        let sourceID: String
        let filePath: String
        let revision: String?
        let fileSize: Int64
        let lastModified: Date?

        init(_ song: Song) {
            songID = song.id
            sourceID = song.sourceID
            filePath = song.filePath
            revision = song.revision
            fileSize = song.fileSize
            lastModified = song.lastModified
        }
    }

    init(store: TVStore, engine: TVAudioEngine, publishesPresentation: Bool = true) {
        self.store = store
        self.engine = engine
        self.publishesPresentation = publishesPresentation
        observeReplayGainSettings()
        if publishesPresentation {
            Task { @MainActor [weak self, weak store] in
                guard let self, let store else { return }
                self.wordLyricsDiscovery = PlaybackWordLyricsDiscovery(
                    playback: { [weak store] in
                        guard let store else { return .init(isPlaying: false, isSpokenWord: false) }
                        return .init(
                            song: store.isLiveRadio ? nil : store.currentSongID.flatMap { store.playableSong(id: $0) },
                            isPlaying: store.isPlaying, isSpokenWord: store.currentItemIsSpokenWord
                        )
                    },
                    load: { [weak self] song in
                        await self?.lyricsTask?.value
                        return await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) ?? []
                    },
                    didInstall: { [weak self, weak store] song, lines in
                        guard let self, let store, store.currentSongID == song.id else { return }
                        self.applyLoadedLyrics(lines, duration: song.duration, forSongID: song.id, store: store)
                    }
                )
            }
        }
    }

    func resolveRadioStream(
        for station: RadioStation,
        requestID: UUID,
        forceRefresh: Bool
    ) async throws -> TVResolvedRadioStream {
        guard let store else { throw CancellationError() }
        try ensureCurrent(requestID, store: store)

        if !station.requiresSourceStreamResolution {
            guard let url = station.url else { throw StreamResolveError.cannotBuildURL }
            guard RadioImportParser.isPlaylistWrapper(station.streamURL) else {
                return TVResolvedRadioStream(url: url, headers: [:])
            }
            // SHOUTcast 这类 `.pls` / `.m3u` 包装播放器不认,取回清单拆出真实流地址。
            let attempts = TVRadioPlaylistAttempts()
            let unwrapped = try await RadioImportParser.unwrappedStreamURL(
                station.streamURL,
                fetch: { candidate in
                    do {
                        let text = try await TVRadioPlaylistFetcher.text(
                            at: candidate,
                            asksForCleartext: await attempts.cleartextCouldHelp
                        )
                        await attempts.noteFetched()
                        return text
                    } catch {
                        await attempts.noteFailure(error)
                        throw error
                    }
                }
            )
            guard let unwrapped else {
                // 能取的写法都没取到清单,剩下的只有一个用户没允许的明文地址:告诉用户换直接的流地址或 https。
                if await attempts.blamesCleartext {
                    throw TVRadioPlaylistError.cleartextNotFetched
                }
                throw StreamResolveError.cannotBuildURL
            }
            guard let streamURL = URL(string: unwrapped) else { throw StreamResolveError.cannotBuildURL }
            try ensureCurrent(requestID, store: store)
            return TVResolvedRadioStream(url: streamURL, headers: [:])
        }

        guard let sourceID = station.sourceID,
              let source = store.sourcesStore.source(id: sourceID),
              source.isEnabled,
              !source.isDeleted else {
            throw StreamResolveError.cannotBuildURL
        }
        if forceRefresh {
            await registry.invalidateSession(for: source)
            try ensureCurrent(requestID, store: store)
        }
        let credential = TVCredentialStore.credential(
            for: source,
            bundle: store.credentialBundle
        )
        let resolved = try await resolveStream(
            song: station.playbackSong,
            source: source,
            credential: credential,
            requestID: requestID,
            retried: false
        )
        try ensureCurrent(requestID, store: store)
        guard let scheme = resolved.url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              resolved.url.host?.isEmpty == false,
              resolved.url.user == nil,
              resolved.url.password == nil else {
            throw StreamResolveError.cannotBuildURL
        }
        return TVResolvedRadioStream(url: resolved.url, headers: resolved.headers)
    }

    func cancelAuxiliaryTasks() {
        replayGainTask?.cancel()
        replayGainTask = nil
        replayGainSelection = nil
        replayGainSnapshot = nil
        engine.replayGainPlaybackInfo = .init(enabled: TVReplayGainSettings.shared.enabled)
        replayGainAnalysisIdentity = nil
        replayGainToken = UUID()
        lyricsTask?.cancel()
        lyricsTask = nil
        appleMusicContinuationTask?.cancel()
        appleMusicContinuationTask = nil
        playbackMetadataTask?.cancel()
        playbackMetadataTask = nil
        playbackMetadataTaskIdentity = nil
        playbackMetadataTaskToken = nil
    }

    func radioPlaybackIssue(for error: Error, station: RadioStation) -> TVPlaybackIssue {
        if error as? TVRadioPlaylistError == .cleartextNotFetched {
            return .failed(PMString("ext.tv.radio.playlistCleartext"))
        }
        if let streamError = error as? StreamResolveError {
            let sourceName = station.sourceID
                .flatMap { store?.sourcesStore.source(id: $0)?.name }
                ?? station.sourceName
                ?? station.name
            return issue(for: streamError, sourceName: sourceName)
        }
        return .failed(error.localizedDescription)
    }

    func play(
        songID: String,
        requestID: UUID,
        preferMusicVideo: Bool = false,
        startAt: Double = 0,
        autoPlay: Bool = true,
        playbackSongOverride: Song? = nil
    ) async {
        cancelAuxiliaryTasks()
        // 换歌先把系统播放器放下:它独占音频会话,不先停就会和本机引擎互抢。
        // 若这次要播的还是 Apple Music,下面的移交会重新接管。
        releaseAppleMusicIfNeeded()
        // Keep the store alive for the whole asynchronous playback setup. A queued
        // task may otherwise outlive TVStore and turn an `unowned` access into a trap.
        guard let store, isCurrent(requestID, store: store) else { return }
        let backgroundTask = TVScopedBackgroundTask(enabled: publishesPresentation, name: "primuse.tv.track-transition")
        defer {
            backgroundTask.end()
            if isCurrent(requestID, store: store), let issue = playbackIssue {
                engine.failPreparation(issue.message)
            }
        }
        playbackIssue = nil
        downloadQuotaFailure = nil
        guard let song = playbackSongOverride ?? store.playableSong(id: songID) else {
            plog("🎬 TV play: song not found id=\(songID)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .failed(PMString("ext.tv.playback.songNotFound"))
            return
        }
        guard let source = store.sourcesStore.source(id: song.sourceID) else {
            plog("🎬 TV play: NO source for '\(song.title)' sourceID=\(song.sourceID)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .unsupported(song.sourceID)
            return
        }
        // Apple Music 只有 MusicKit 能播,而且它独占音频会话:在碰任何本机解码 /
        // 直连读取之前就整条移交出去,自家引擎先停。与 iPhone 端 `yieldToAppleMusic`
        // 同一套语义,只是电视端的播放入口唯一,复用现成的 requestID 当代次即可,
        // 不需要手机端那层用来给目录直接点播解耦的通知。
        if AppleMusicTVPlaybackPolicy.usesSystemPlayer(sourceType: source.type, sourceID: song.sourceID) {
            await playAppleMusic(song: song, source: source, requestID: requestID, startAt: startAt, autoPlay: autoPlay)
            return
        }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        if let mix = store.embeddedKaraokeFile, mix.songID == song.id {
            engine.load(url: mix.url, fileExtension: "caf", title: song.title,
                        artist: store.library.artistDisplayName(for: song) ?? "", album: song.albumTitle ?? "",
                        duration: song.duration, isVideo: false,
                        cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime)
            await configureReplayGain(song: song, requestID: requestID, initial: nil)
            guard isCurrent(requestID, store: store) else { return }
            engine.startPlayback(at: startAt, autoPlay: autoPlay)
            if store.lyrics.isEmpty { loadLyrics(song: song, source: source, credential: credential, requestID: requestID) }
            return
        }
        var asset = playbackAsset(for: song, preferMusicVideo: preferMusicVideo)
        if asset.song.isStreamDescriptor {
            do {
                asset = try await resolveSTRMPlaybackAsset(asset, source: source, credential: credential, requestID: requestID)
            } catch is CancellationError {
                return
            } catch {
                plog("🎬 TV play: STRM resolve error — \(error)")
                guard isCurrent(requestID, store: store) else { return }
                playbackIssue = .failed(Self.failureText(error))
                return
            }
        }
        engine.requestOutputSampleRate(OutputSampleRateRequestPolicy.requestedSampleRate(
            enabled: UserDefaults.standard.bool(forKey: TVAudioEngine.matchSongSampleRateKey),
            sourceSampleRate: asset.song.sampleRate, isVideo: asset.isVideo
        ))
        if asset.isVideo, asset.needsConversion {
            await playConvertedMusicVideo(
                asset, song: song, source: source, credential: credential,
                requestID: requestID, startAt: startAt, autoPlay: autoPlay
            )
            return
        }
        let playbackSong = asset.song
        let displayArtistName = store.library.artistDisplayName(for: song) ?? ""
        let mediaKey = TVLoadedMediaIdentity.key(for: playbackSong, isVideo: asset.isVideo)
        engine.primeLoadingMetadata(
            title: song.title, artist: displayArtistName, album: song.albumTitle ?? "", duration: song.duration
        )
        plog("🎬 TV play: '\(song.title)' src=\(source.type.rawValue)/\(source.name) video=\(asset.isVideo) path=\(playbackSong.filePath.suffix(40))")
        if !asset.isVideo, let mediaKey,
           engine.retargetParkedAVPlayerItem(
               mediaKey: mediaKey, title: song.title, artist: displayArtistName,
               album: song.albumTitle ?? "", duration: song.duration,
               cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime
           ) {
            plog("🎬 TV play: reused active AVPlayerItem for '\(song.title)'")
            if let header = RemoteWAVProbeCache.shared.entry(for: mediaKey)?.header {
                applyPlaybackTechnicalInfo(
                    sampleRate: header.sampleRate, bitRate: header.bitRateKbps, bitDepth: header.bitDepth,
                    songID: song.id, requestID: requestID, store: store
                )
            }
            await finishLoadedPlayback(
                song: song, source: source, credential: credential,
                requestID: requestID, startAt: startAt, autoPlay: autoPlay
            )
            return
        }
        let format = AudioFormat.from(fileExtension: asset.fileExtension) ?? playbackSong.fileFormat
        let wavProbeOutcome: RemoteWAVPlaybackPolicy.ProbeOutcome?
        var preResolvedStream: ResolvedStream?
        if !asset.isVideo, !playbackSong.isDiscImageTrack, format == .wav {
            do {
                let probe = try await probeWAVPayload(
                    asset: asset, mediaKey: mediaKey, source: source, credential: credential,
                    requestID: requestID, canAdoptPrepared: startAt <= 0 && playbackSongOverride == nil
                )
                guard isCurrent(requestID, store: store) else { return }
                wavProbeOutcome = probe.outcome
                preResolvedStream = probe.resolvedStream
                if let header = probe.header {
                    applyPlaybackTechnicalInfo(
                        sampleRate: header.sampleRate, bitRate: header.bitRateKbps, bitDepth: header.bitDepth,
                        songID: song.id, requestID: requestID, store: store
                    )
                }
            } catch is CancellationError {
                return
            } catch let failure as HTTPResponseFailure {
                plog("🎬 TV play: WAV probe failed status=\(failure.statusCode)")
                guard isCurrent(requestID, store: store) else { return }
                playbackIssue = .failed(TVSourceErrorText.message(error: failure))
                return
            } catch let error as StreamResolveError {
                plog("🎬 TV play: WAV resolve FAILED — \(error)")
                guard isCurrent(requestID, store: store) else { return }
                let failure = await resolveFailureIssue(
                    error, song: playbackSong, source: source, credential: credential, requestID: requestID
                )
                guard isCurrent(requestID, store: store) else { return }
                playbackIssue = failure
                return
            } catch {
                plog("🎬 TV play: WAV probe transport error — \(error)")
                guard isCurrent(requestID, store: store) else { return }
                playbackIssue = .failed(Self.failureText(error))
                return
            }
        } else {
            wavProbeOutcome = nil
        }
        let serverTranscodesWMA = format == .wma && source.type.isSubsonicFamily && asset.directStream == nil
        let delivery = TVPlaybackFormatRoutingPolicy.delivery(
            for: format, isVideo: asset.isVideo, serverTranscodesWMA: serverTranscodesWMA,
            wavProbeOutcome: wavProbeOutcome, isDiscImageTrack: playbackSong.isDiscImageTrack
        )

        if case .decodedTemporaryFile(let decoderExtension, let decoder, let inspectWAV) = delivery {
            plog("🎬 TV play: decoded '\(decoderExtension)' via \(decoder) → complete local file")
            await playNonNative(
                song: playbackSong, mediaKey: mediaKey, source: source, credential: credential,
                ext: decoderExtension, decoder: decoder, directStream: asset.directStream,
                inspectWAVAfterDownload: inspectWAV, requestID: requestID, startAt: startAt, autoPlay: autoPlay
            )
            guard isCurrent(requestID, store: store) else { return }
            return
        }
        let playbackExtension: String
        if case .avPlayer(let fileExtension) = delivery { playbackExtension = fileExtension }
        else { playbackExtension = asset.fileExtension }
        if let directStream = asset.directStream {
            guard isCurrent(requestID, store: store) else { return }
            engine.load(url: directStream.url, headers: directStream.headers, fileExtension: playbackExtension,
                        title: song.title, artist: displayArtistName, album: song.albumTitle ?? "",
                        duration: song.duration, isVideo: asset.isVideo,
                        cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime, mediaKey: mediaKey)
            await finishLoadedPlayback(song: song, source: source, credential: credential,
                                       requestID: requestID, startAt: startAt, autoPlay: autoPlay)
            return
        }
        // 协议直连(SMB/NFS/FTP/SFTP):用原生协议库按 range 读字节直接喂 AVPlayer,不经 iPhone
        // 中继。建得出 reader 即走直连;建不出(配置缺失)回落到 resolveStream(中继 / 其它)。
        if let reader = Self.makeDirectReader(source: source, song: playbackSong, credential: credential) {
            plog("🎬 TV play: direct protocol \(source.type.rawValue)")
            guard isCurrent(requestID, store: store) else { return }
            let seed = asset.isVideo ? nil : Self.playbackSeed(for: playbackSong)
            engine.load(reader: seed.map { TVSeededByteRangeReader(inner: reader, seed: $0) } ?? reader,
                        fileExtension: playbackExtension, title: song.title, artist: displayArtistName,
                        album: song.albumTitle ?? "", duration: song.duration, isVideo: asset.isVideo,
                        cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime, mediaKey: mediaKey)
            await finishLoadedPlayback(song: song, source: source, credential: credential,
                                       requestID: requestID, startAt: startAt, autoPlay: autoPlay)
            return
        }
        do {
            let resolved: ResolvedStream
            // 下一首在上一首播放时已经解析好(见 `PreparedStream`):直接用,切歌时不再等连接检查、
            // 网盘换下载链接。CUE、播放时间段、从中间续播照常解析。
            if let preResolvedStream {
                resolved = preResolvedStream
            } else if !asset.isVideo, startAt <= 0, playbackSongOverride == nil,
                      let prepared = await takePreparedStream(for: playbackSong, source: source, credential: credential) {
                resolved = prepared
            } else {
                resolved = try await resolveStream(
                    song: playbackSong, source: source, credential: credential, requestID: requestID, retried: false
                )
            }
            try ensureCurrent(requestID, store: store)
            plog("🎬 TV play: resolved → host=\(resolved.url.host ?? "?") headers=\(resolved.headers.count)")
            guard isCurrent(requestID, store: store) else { return }
            engine.load(url: resolved.url, headers: resolved.headers, fileExtension: playbackExtension,
                        title: song.title, artist: displayArtistName, album: song.albumTitle ?? "",
                        duration: song.duration, isVideo: asset.isVideo,
                        cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime,
                        seed: asset.isVideo ? nil : Self.playbackSeed(for: playbackSong),
                        transferSourceID: source.id, mediaKey: mediaKey)
            await finishLoadedPlayback(song: song, source: source, credential: credential,
                                       requestID: requestID, startAt: startAt, autoPlay: autoPlay)
        } catch is CancellationError {
            return
        } catch let failure as HTTPResponseFailure {
            plog("🎬 TV play: request failed status=\(failure.statusCode)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .failed(TVSourceErrorText.message(error: failure))
        } catch let error as StreamResolveError {
            plog("🎬 TV play: resolve FAILED — \(error)")
            guard isCurrent(requestID, store: store) else { return }
            let failure = await resolveFailureIssue(
                error, song: playbackSong, source: source, credential: credential, requestID: requestID
            )
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = failure
        } catch {
            plog("🎬 TV play: resolve error — \(error)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .failed(Self.failureText(error))
        }
    }

    /// Retained for diagnostics/tests; the actual decision uses the shared
    /// `AudioFormat.requiresFFmpeg` contract plus explicit transcode/probe data.
    static let nativeFormats = Set(
        AudioFormat.allCases.lazy.filter { !$0.requiresFFmpeg }.map(\.rawValue)
    )

    private struct PlaybackAsset {
        var song: Song
        var fileExtension: String
        var isVideo: Bool
        var directStream: ResolvedStream?
        /// MKV/AVI/FLV… video that must be rewritten into MP4 before AVPlayer.
        var needsConversion = false
    }

    private func playbackAsset(for song: Song, preferMusicVideo: Bool) -> PlaybackAsset {
        // 独立 MV(媒体本体是视频)不看 preferMusicVideo —— 没有独立音频可回落。
        // 当节目听的视频(#365)能只放声音时,听播放页上的选择,和 iPhone 同一套规则。
        let isStandaloneVideo = song.isStandaloneMusicVideo
        let wantsVideo = SpokenWordVideoPolicy.usesVideoPipeline(
            isStandaloneVideo: isStandaloneVideo,
            hasSidecarVideo: !isStandaloneVideo,
            isSpokenWord: isStandaloneVideo && SpokenWordStore.shared.isSpokenWord(song),
            showsSpokenWordVideo: store?.showsSpokenWordVideo ?? SpokenWordVideoPolicy.defaultShowsVideo,
            musicVideoModeEnabled: preferMusicVideo,
            forcesAudioOnly: false,
            supportsAudioOnly: isStandaloneVideo && SpokenWordVideoPolicy.supportsAudioOnly(
                path: song.filePath,
                fallbackExtension: song.fileFormat.rawValue
            )
        )
        guard wantsVideo,
              let path = normalizedMusicVideoPath(for: song) else {
            return PlaybackAsset(
                song: song,
                fileExtension: song.fileFormat.rawValue.lowercased(),
                isVideo: false,
                directStream: nil
            )
        }
        let format = MusicVideoCompatibilityPolicy.format(for: song, path: path)
        let needsConversion = MusicVideoCompatibilityPolicy.needsConversion(path: path, for: song)
        guard let videoFormat = format, videoFormat.isNativelyPlayable || needsConversion else {
            return PlaybackAsset(song: song, fileExtension: song.fileFormat.rawValue.lowercased(), isVideo: false, directStream: nil)
        }
        let ext = videoFormat.rawValue
        var videoSong = song
        videoSong.filePath = path
        videoSong.fileFormat = AudioFormat.from(fileExtension: ext) ?? song.fileFormat
        videoSong.isoAudioTrack = nil
        // sidecar MV 的 size 未知(目录列举给的是音频的), 置 0 让下游自己探;
        // 独立 MV 的 fileSize 就是视频本身, 保留供 range 读取用。
        videoSong.fileSize = song.isStandaloneMusicVideo || song.usesEmbeddedMusicVideo ? song.fileSize : 0
        let directStream: ResolvedStream? = URL(string: path).flatMap { url in
            guard let scheme = url.scheme, !song.usesEmbeddedMusicVideo || ["http", "https"].contains(scheme.lowercased()) else { return nil }
            return ResolvedStream(url: url)
        }
        return PlaybackAsset(song: videoSong, fileExtension: ext, isVideo: true, directStream: directStream, needsConversion: needsConversion)
    }

    private func resolveSTRMPlaybackAsset(
        _ asset: PlaybackAsset, source: MusicSource, credential: SourceCredential?, requestID: UUID
    ) async throws -> PlaybackAsset {
        guard let store else { throw CancellationError() }
        let descriptor = try await readSTRMDescriptor(song: asset.song, source: source, credential: credential)
        try ensureCurrent(requestID, store: store)

        var resolvedSong = asset.song
        resolvedSong.fileFormat = descriptor.format
        resolvedSong.fileSize = 0
        switch descriptor.target {
        case .remote(let url):
            return PlaybackAsset(
                song: resolvedSong, fileExtension: descriptor.format.rawValue.lowercased(),
                isVideo: false, directStream: ResolvedStream(url: url)
            )
        case .sourcePath(let reference):
            guard let path = STRMSourcePathResolver.resolve(reference, relativeTo: asset.song.filePath) else {
                throw STRMDescriptorError.invalidTarget
            }
            if source.type == .webdav,
               let wrapper = try? await registry.resolve(for: asset.song, source: source, credential: credential),
               let originURL = OpenListSTRMTargetResolver.resolve(path, wrapperURL: wrapper.url) {
                return PlaybackAsset(
                    song: resolvedSong, fileExtension: descriptor.format.rawValue.lowercased(),
                    isVideo: false, directStream: ResolvedStream(url: originURL, headers: wrapper.headers)
                )
            }
            resolvedSong.filePath = path
            return PlaybackAsset(
                song: resolvedSong, fileExtension: descriptor.format.rawValue.lowercased(),
                isVideo: false, directStream: nil
            )
        }
    }

    private func readSTRMDescriptor(song: Song, source: MusicSource, credential: SourceCredential?) async throws -> STRMDescriptor {
        let maximum = Int64(STRMDescriptorParser.maximumByteCount)
        if let reader = Self.makeDirectReader(source: source, song: song, credential: credential) {
            do {
                let size = try await reader.contentLength()
                guard size > 0 else { throw STRMDescriptorError.empty }
                let data = try await reader.read(offset: 0, length: min(size, maximum + 1))
                await reader.close()
                return try STRMDescriptorParser.parse(data)
            } catch {
                await reader.close()
                throw error
            }
        }
        let resolved = try await registry.resolve(for: song, source: source, credential: credential)
        var request = URLRequest(url: resolved.url)
        for (key, value) in resolved.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("bytes=0-\(maximum)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await StreamResolverHTTPTransport.data(
            for: request, session: Self.lyricsSession, maximumBytes: Int(maximum) + 1
        )
        if let http = response as? HTTPURLResponse, !(http.statusCode == 200 || http.statusCode == 206) {
            throw StreamResolveError.badServerResponse(http.statusCode)
        }
        return try STRMDescriptorParser.parse(data)
    }

    private struct WAVProbeResult {
        let outcome: RemoteWAVPlaybackPolicy.ProbeOutcome
        let header: WAVEHeaderParser.AudioInfo?
        let resolvedStream: ResolvedStream?
    }

    private func probeWAVPayload(
        asset: PlaybackAsset, mediaKey: String?, source: MusicSource,
        credential: SourceCredential?, requestID: UUID, canAdoptPrepared: Bool
    ) async throws -> WAVProbeResult {
        if let mediaKey, let cached = RemoteWAVProbeCache.shared.entry(for: mediaKey) {
            return WAVProbeResult(outcome: cached.outcome, header: cached.header, resolvedStream: nil)
        }
        let maximum = Int64(256 * 1_024)
        var resolvedStream: ResolvedStream?
        do {
            let prefix: Data
            var totalLength: Int64?
            if let directStream = asset.directStream {
                let fetched = try await fetchHTTPPrefix(
                    directStream, maximumLength: maximum, redirectMode: source.type == .fnMusic ? .fnMusic : .safe
                )
                prefix = fetched.data; totalLength = fetched.totalLength
            } else if let reader = Self.makeDirectReader(source: source, song: asset.song, credential: credential) {
                do {
                    let total = try await reader.contentLength()
                    prefix = try await reader.read(offset: 0, length: min(maximum, total))
                    totalLength = total
                    await reader.close()
                } catch {
                    await reader.close()
                    throw error
                }
            } else {
                let resolved: ResolvedStream
                if canAdoptPrepared,
                   let prepared = await takePreparedStream(for: asset.song, source: source, credential: credential) {
                    resolved = prepared
                } else {
                    resolved = try await resolveStream(
                        song: asset.song, source: source, credential: credential, requestID: requestID, retried: false
                    )
                }
                resolvedStream = resolved
                let fetched = try await fetchHTTPPrefix(
                    resolved, maximumLength: maximum, redirectMode: source.type == .fnMusic ? .fnMusic : .safe
                )
                prefix = fetched.data; totalLength = fetched.totalLength
            }
            guard let store else { throw CancellationError() }
            try ensureCurrent(requestID, store: store)
            switch AudioFileSignaturePolicy.inspect(prefix) {
            case .dtsInWave, .dts:
                if let mediaKey { RemoteWAVProbeCache.shared.store(.init(outcome: .dts), for: mediaKey) }
                return WAVProbeResult(outcome: .dts, header: nil, resolvedStream: resolvedStream)
            case .riffWave:
                let header = WAVEHeaderParser.parse(prefix)
                if let mediaKey { RemoteWAVProbeCache.shared.store(.init(outcome: .pcm, header: header), for: mediaKey) }
                let seedKey = TVPlaybackPrefetchStore.key(for: asset.song)
                if let totalLength, totalLength > 0, !prefix.isEmpty,
                   asset.song.fileSize <= 0 || totalLength == asset.song.fileSize,
                   (TVPlaybackPrefetchStore.shared.seed(for: seedKey)?.head.count ?? 0) < prefix.count {
                    TVPlaybackPrefetchStore.shared.store(
                        TVPlaybackSeed(
                            head: prefix, tail: Data(), totalLength: totalLength,
                            contentTypeIdentifier: UTType(filenameExtension: "wav")?.identifier
                        ),
                        for: seedKey, nextSongKey: seedKey
                    )
                }
                return WAVProbeResult(outcome: .pcm, header: header, resolvedStream: resolvedStream)
            default:
                return WAVProbeResult(outcome: .unavailable, header: nil, resolvedStream: resolvedStream)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as StreamResolveError {
            throw error
        } catch let failure as HTTPResponseFailure {
            throw failure
        } catch {
            if TVRemoteFailureText.failure(for: error) != nil { throw error }
            plog("🎬 TV WAV probe unavailable — \(error.localizedDescription)")
            return WAVProbeResult(outcome: .unavailable, header: nil, resolvedStream: resolvedStream)
        }
    }

    private func fetchHTTPPrefix(
        _ stream: ResolvedStream, maximumLength: Int64, redirectMode: StreamResolverHTTPRedirectMode
    ) async throws -> (data: Data, totalLength: Int64?) {
        guard let range = SafeByteRange.httpHeader(offset: 0, length: maximumLength) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: stream.url)
        request.timeoutInterval = 10
        for (key, value) in stream.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        var attempt = 0
        let data: Data
        let response: URLResponse
        while true {
            do {
                (data, response) = try await StreamResolverHTTPTransport.data(
                    for: request, session: Self.lyricsSession, maximumBytes: Int(maximumLength), redirectMode: redirectMode
                )
                break
            } catch {
                if attempt == 0, !Task.isCancelled, !NetworkPathState.isUnavailable,
                   TVStreamChunkRetryPolicy.isTransientTransportError(error) {
                    attempt += 1
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                throw error
            }
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 206:
            guard let total = HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count, requestedOffset: 0, requestedLength: maximumLength
            ) else { throw URLError(.badServerResponse) }
            return (data, total)
        case 200:
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count, requestedOffset: 0, requestedLength: maximumLength
            ) else { throw URLError(.badServerResponse) }
            return (data, Int64(data.count))
        case 405, 416, 501:
            throw URLError(.badServerResponse)
        default:
            if let failure = TVHTTPRangeResponsePolicy.httpFailure(for: http) { throw failure }
            throw StreamResolveError.badServerResponse(http.statusCode)
        }
    }

    private func normalizedMusicVideoPath(for song: Song) -> String? {
        guard let raw = song.mvPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.isEmpty == false else { return nil }
        if URL(string: raw)?.scheme != nil { return raw }
        if raw.hasPrefix("/") || raw.contains("/") { return raw }

        let dir = (song.filePath as NSString).deletingLastPathComponent
        guard dir.isEmpty == false, dir != "." else { return raw }
        return (dir as NSString).appendingPathComponent(raw)
    }

    /// 非原生格式:下载整文件到临时路径,交给 SFBAudioEngine 本机解码播放。
    // MARK: - Apple Music(系统播放器接管)

    private func playAppleMusic(
        song: Song, source: MusicSource, requestID: UUID, startAt: Double, autoPlay: Bool
    ) async {
        guard let store, isCurrent(requestID, store: store) else { return }
        guard let itemID = AppleMusicTVPlaybackPolicy.itemID(fromFilePath: song.filePath) else {
            playbackIssue = .failed(PMString("ext.tv.appleMusic.itemMissing"))
            return
        }
        guard await playAppleMusicItem(
            itemID: itemID, fallbackDuration: song.duration, requestID: requestID, startAt: startAt, autoPlay: autoPlay
        ) else { return }
        loadLyrics(song: song, source: source, credential: nil, requestID: requestID)
    }

    /// 播放一条 Apple Music 目录搜索结果。目录里的歌不在本机曲库中,
    /// 所以不走 `play(songID:)` 那条要先查曲库的路。
    func playAppleMusicCatalogItem(
        itemID: String, duration: TimeInterval, requestID: UUID, startAt: Double = 0, autoPlay: Bool = true
    ) async {
        cancelAuxiliaryTasks()
        releaseAppleMusicIfNeeded()
        guard let store, isCurrent(requestID, store: store) else { return }
        playbackIssue = nil
        let started = await playAppleMusicItem(
            itemID: itemID, fallbackDuration: duration, requestID: requestID, startAt: startAt, autoPlay: autoPlay
        )
        // 和曲库队列同一个「播完继续播放相似歌曲」开关;循环开着时不续。
        guard started, isCurrent(requestID, store: store), store.repeatMode == .off,
              UserDefaults.standard.object(forKey: TVStore.autoContinueSimilarKey) as? Bool ?? true else { return }
        appleMusicContinuationTask?.cancel()
        appleMusicContinuationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.appleMusicPlayer.appendSimilarCatalogSongs(seedItemID: itemID) {
                self.isCurrent(requestID, store: store)
            }
        }
    }

    /// 播放 Apple Music 的一个集合:专辑、艺术家热门曲目或用户歌单。
    /// 专辑可以从其中一首开始(专辑页「Apple Music 上的其余曲目」)。
    enum AppleMusicCollection: Equatable {
        case album(id: String, startTrackID: String? = nil)
        case artistTopSongs(id: String)
        case libraryPlaylist(id: String)
    }

    func playAppleMusicCollection(
        _ collection: AppleMusicCollection,
        fallbackDuration: TimeInterval,
        requestID: UUID,
        autoPlay: Bool = true
    ) async {
        cancelAuxiliaryTasks()
        releaseAppleMusicIfNeeded()
        guard let store, isCurrent(requestID, store: store) else { return }
        playbackIssue = nil
        await runAppleMusicStart(
            fallbackDuration: fallbackDuration,
            requestID: requestID,
            start: { [weak self] player in
                guard let self else { throw CancellationError() }
                _ = self
                switch collection {
                case .album(let id, let startTrackID):
                    return try await player.playAlbum(id: id, startTrackID: startTrackID, autoPlay: autoPlay,
                                                      canContinue: { self.isCurrent(requestID, store: store) })
                case .artistTopSongs(let id):
                    return try await player.playArtistTopSongs(id: id, autoPlay: autoPlay,
                                                               canContinue: { self.isCurrent(requestID, store: store) })
                case .libraryPlaylist(let id):
                    return try await player.playLibraryPlaylist(id: id, autoPlay: autoPlay,
                                                                canContinue: { self.isCurrent(requestID, store: store) })
                }
            },
            startAt: 0,
            autoPlay: autoPlay
        )
    }

    /// 真正的移交动作。返回 false 表示没能开播(已经报过错或被新请求取代)。
    @discardableResult
    private func playAppleMusicItem(
        itemID: String, fallbackDuration: TimeInterval, requestID: UUID, startAt: Double, autoPlay: Bool
    ) async -> Bool {
        await runAppleMusicStart(
            fallbackDuration: fallbackDuration, requestID: requestID,
            start: { [weak self] player in
                guard let self, let store = self.store else { throw CancellationError() }
                return try await player.play(itemID: itemID, startAt: startAt, autoPlay: autoPlay,
                                             canContinue: { self.isCurrent(requestID, store: store) })
            },
            startAt: startAt, autoPlay: autoPlay
        )
    }

    /// 单曲与集合共用的移交骨架:停本机引擎 → 交给系统播放器 → 回灌状态。
    @discardableResult
    private func runAppleMusicStart(
        fallbackDuration: TimeInterval, requestID: UUID,
        start: @escaping @MainActor (TVAppleMusicPlayer) async throws -> TimeInterval,
        startAt: Double, autoPlay: Bool
    ) async -> Bool {
        guard let store, isCurrent(requestID, store: store) else { return false }
        let player = appleMusicPlayer
        // 先让出音频会话:只 pause 不够,AVPlayer 仍持有会话,MusicKit 起播会抢。
        engine.beginExternalPlayback(
            duration: fallbackDuration,
            transport: TVAudioEngine.ExternalTransport(
                pause: { [weak player] in player?.pause() },
                resume: { [weak player] in Task { @MainActor in await player?.resume() } },
                seek: { [weak player] seconds in player?.seek(to: seconds) },
                stop: { [weak player] in player?.stop() }
            )
        )
        do {
            let duration = try await start(player)
            guard isCurrent(requestID, store: store) else { engine.endExternalPlayback(); return false }
            engine.updateExternalPlayback(
                currentTime: startAt, duration: duration > 0 ? duration : fallbackDuration, isPlaying: autoPlay
            )
            startAppleMusicMirror(requestID: requestID)
            return true
        } catch is CancellationError {
            if isCurrent(requestID, store: store) { engine.endExternalPlayback() }
            return false
        } catch {
            guard isCurrent(requestID, store: store) else { return false }
            let message = Self.appleMusicFailureMessage(error)
            engine.failExternalPlayback(message)
            playbackIssue = .failed(message)
            player.stop()
            player.stopMirroring()
            return false
        }
    }

    /// 把系统播放器的状态回灌进引擎。界面读的始终是引擎那一份,所以进度条、
    /// 逐字歌词、正在播放页都不需要知道换了播放器。
    private func startAppleMusicMirror(requestID: UUID) {
        appleMusicPlayer.startMirroring { [weak self] tick in
            guard let self, let store = self.store,
                  self.isCurrent(requestID, store: store) else { return }
            _ = store
            self.engine.updateExternalPlayback(
                currentTime: tick.currentTime,
                duration: tick.duration,
                isPlaying: tick.isPlaying
            )
            if let song = tick.song,
               store.nowPlaying.sourcePath != song.id
                || store.nowPlaying.title != song.title
                || store.nowPlaying.artist != song.artist
                || store.nowPlaying.album != song.album
                || store.nowPlaying.coverRef != song.artworkURL {
                store.nowPlaying.title = song.title
                store.nowPlaying.artist = song.artist
                store.nowPlaying.setAlbum(song.album, version: nil)
                store.nowPlaying.coverRef = song.artworkURL
                store.nowPlaying.sourcePath = song.id
                if let duration = song.duration, duration > 0 {
                    store.nowPlaying.duration = duration
                }
            }
            store.recordAppleMusicCatalogListening(tick, requestID: requestID)
            if tick.didFinish {
                self.appleMusicPlayer.stopMirroring()
                self.engine.externalPlaybackDidEnd()
            }
        }
    }

    /// 播放其它来源前调用:把系统播放器彻底放下,音频会话交还引擎。
    /// 引擎的 `stop()` 会顺带调用装好的 `stop` 钩子,所以这里只需要触发它。
    func releaseAppleMusicIfNeeded() {
        guard engine.isExternallyDriven else { return }
        engine.endExternalPlayback()
    }

    private static func appleMusicFailureMessage(_ error: Error) -> String {
        guard let failure = error as? TVAppleMusicPlayer.StartFailure else {
            return error.localizedDescription
        }
        switch failure {
        case .itemNotFound:
            return PMString("ext.tv.appleMusic.itemMissing")
        case .playbackFailed(let detail):
            return detail.isEmpty ? PMString("ext.tv.appleMusic.failed") : detail
        case .notAuthorized(let readiness):
            switch readiness {
            case .needsAuthorization, .denied:
                return PMString("ext.tv.appleMusic.needsAuthorization")
            case .restricted:
                return PMString("ext.tv.appleMusic.restricted")
            case .needsSubscription:
                return PMString("ext.tv.appleMusic.needsSubscription")
            case .ready:
                return PMString("ext.tv.appleMusic.failed")
            }
        }
    }

    private func finishLoadedPlayback(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID,
        startAt: Double,
        autoPlay: Bool,
        initialReplayGain: ReplayGainAdjustment? = nil
    ) async {
        await configureReplayGain(song: song, requestID: requestID, initial: initialReplayGain)
        guard let store, isCurrent(requestID, store: store) else { return }
        engine.startPlayback(at: startAt, autoPlay: autoPlay)
        guard publishesPresentation else { return }
        loadLyrics(song: song, source: source, credential: credential, requestID: requestID)
        schedulePlaybackMetadataRead(
            song: song,
            source: source,
            credential: credential,
            requestID: requestID
        )
        store.readContainerCodecForPlayback(song: song, source: source, credential: credential)
    }

    private func observeReplayGainSettings() {
        let wasSupported = replayGainSelection.map { ReplayGainAnalysisService.supports($0.0) }
        let oldSelectionID = replayGainSelection?.1
        let wasEnabled = TVReplayGainSettings.shared.enabled
        let oldMode = TVReplayGainSettings.shared.mode
        let oldShuffled = store?.shuffleEnabled
        withObservationTracking {
            _ = TVReplayGainSettings.shared.enabled
            _ = TVReplayGainSettings.shared.mode
            _ = TVReplayGainSettings.shared.preampDB
            _ = store?.shuffleEnabled
            _ = store?.queueSongIDs
            _ = replayGainSelection.map { ReplayGainAnalysisService.supports($0.0) }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let (song, requestID) = self.replayGainSelection {
                    if wasEnabled != TVReplayGainSettings.shared.enabled
                        || oldMode != TVReplayGainSettings.shared.mode || oldShuffled != self.store?.shuffleEnabled
                        || (oldSelectionID == requestID && wasSupported != ReplayGainAnalysisService.supports(song)) {
                        self.replayGainSnapshot = nil
                    }
                    await self.configureReplayGain(song: song, requestID: requestID)
                }
                self.observeReplayGainSettings()
            }
        }
    }

    private func replayGainAlbum(for song: Song) -> [Song] {
        guard let store else { return [song] }
        let candidates = song.albumID.map { store.library.albumSongs($0) } ?? [song]
        let album = candidates.filter { ReplayGainAnalysisService.supports($0) && ReplayGainPolicy.albumKey(for: $0) == ReplayGainPolicy.albumKey(for: song) }
        return album.isEmpty ? [song] : album
    }

    private func initialReplayGain(for song: Song, requestID: UUID, url: URL?) async -> ReplayGainAdjustment {
        guard let store, TVReplayGainSettings.shared.enabled, !store.isLiveRadio,
              ReplayGainAnalysisService.supports(song) else { return .init() }
        let queue = store.queueSongIDs.compactMap { store.playableSong(id: $0) }
        let mode = ReplayGainPolicy.effectiveMode(TVReplayGainSettings.shared.mode, song: song, queue: queue, shuffled: store.shuffleEnabled)
        if let snapshot = replayGainSnapshot, snapshot.requestID == requestID {
            return snapshot.value.values
        }
        var values = ReplayGainPolicy.adjustment(for: song, mode: mode)
        var valueMode: ReplayGainMode = mode == .album && song.replayGainAlbumGain?.isFinite == true ? .album : .track
        var origin = ReplayGainPlaybackSnapshot.Origin.tags
        // CUE 分轨的增益记在 .cue 里,整轨文件里多半没有。曲库行没带(能读 CUE 增益之前扫进来的)
        // 时用扫描留下的 .cue 原文补,不联网。
        if !values.hasValue, song.isCueTrack, !song.isDiscImageTrack, let cuePath = song.cueSheetPath {
            let cache = CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: song.sourceID))
            if let data = await cache.latestSheet(path: cuePath),
               let sheet = CueSheetParser.parse(data: data),
               let snapshot = ReplayGainPolicy.cueSheetSnapshot(for: song, sheet: sheet, mode: mode) {
                values = snapshot.values
                valueMode = snapshot.mode
            }
        }
        if !values.hasValue, let url, url.isFileURL {
            let metadata = await FileMetadataReader.read(from: url)
            if mode == .album, let gain = metadata.replayGainAlbumGain {
                values = .init(gain: gain, peak: metadata.replayGainAlbumPeak ?? metadata.replayGainTrackPeak)
                valueMode = .album
            } else {
                values = .init(gain: metadata.replayGainTrackGain, peak: metadata.replayGainTrackPeak)
            }
        }
        if !values.hasValue {
            if let cached = await ReplayGainAnalysisService.cachedSnapshot(for: song, mode: mode, album: replayGainAlbum(for: song), url: url) {
                values = cached.values
                valueMode = cached.mode
                origin = .analysis
            }
        }
        if isCurrent(requestID, store: store) {
            if let snapshot = replayGainSnapshot, snapshot.requestID == requestID {
                return snapshot.value.values
            }
            replayGainSnapshot = (requestID, .init(mode: valueMode, values: values, origin: origin))
        }
        return values
    }

    private func configureReplayGain(song: Song, requestID: UUID, initial: ReplayGainAdjustment? = nil) async {
        let token = UUID()
        replayGainToken = token
        replayGainSelection = (song, requestID)
        let settings = TVReplayGainSettings.shared
        guard settings.enabled, let store, !store.isLiveRadio, ReplayGainAnalysisService.supports(song) else {
            replayGainTask?.cancel()
            replayGainAnalysisIdentity = nil
            engine.setReplayGain(enabled: false, volume: 1)
            engine.replayGainPlaybackInfo = .init(enabled: settings.enabled,
                                                  supported: store?.isLiveRadio != true && ReplayGainAnalysisService.supports(song))
            return
        }
        let values: ReplayGainAdjustment
        if let initial { values = initial }
        else {
            let originalURL = store.embeddedKaraokeFile?.songID == song.id ? nil : engine.replayGainFileURL
            values = await initialReplayGain(for: song, requestID: requestID, url: originalURL)
        }
        guard replayGainToken == token, isCurrent(requestID, store: store) else { return }
        engine.setReplayGain(enabled: true, volume: ReplayGainPolicy.linearGain(gainDB: values.gain, peak: values.peak, preampDB: settings.preampDB))
        engine.replayGainPlaybackInfo = .init(enabled: true, snapshot: replayGainSnapshot?.value, preampDB: settings.preampDB)
        scheduleReplayGainAnalysis()
    }

    private func scheduleReplayGainAnalysis() {
        guard let (song, requestID) = replayGainSelection, let store,
              TVReplayGainSettings.shared.enabled, !store.isLiveRadio,
              ReplayGainAnalysisService.supports(song) else { return }
        let queue = store.queueSongIDs.compactMap { store.playableSong(id: $0) }
        let mode = ReplayGainPolicy.effectiveMode(TVReplayGainSettings.shared.mode, song: song, queue: queue, shuffled: store.shuffleEnabled)
        let songs = ReplayGainPolicy.analysisPlan(
            current: song,
            upcoming: store.upcomingPrefetchSongs(limit: TVStore.upcomingPrefetchCount),
            album: replayGainAlbum(for: song), mode: mode,
            contentKind: { SpokenWordStore.shared.kind(for: $0) }
        )
        let identity = songs.map { ReplayGainAnalysisCache.key(for: $0) }.joined(separator: ":")
        guard replayGainAnalysisIdentity != identity else { return }
        replayGainTask?.cancel()
        replayGainAnalysisIdentity = identity
        let localURL = store.embeddedKaraokeFile?.songID == song.id ? nil : engine.replayGainFileURL
        let knownFiles = localURL.map { [ReplayGainAnalysisCache.key(for: song): $0] } ?? [:]
        replayGainTask = Task(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
                try await ReplayGainAnalysisService.shared.prepare(songs, knownFiles: knownFiles) { [weak self] item in
                    guard let self, let store = self.store else { throw CancellationError() }
                    try self.ensureCurrent(requestID, store: store)
                    if item.id == song.id, let localURL { return KaraokeAudioFile(url: localURL) }
                    return nil
                }
            } catch {
                if !(error is CancellationError) { plog("TV ReplayGain analysis unavailable: \(type(of: error))") }
            }
        }
    }

    private func schedulePlaybackMetadataRead(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID
    ) {
        let identity = PlaybackMetadataIdentity(song)
        if playbackMetadataSelectionIdentity != identity {
            playbackMetadataSelectionIdentity = identity
            playbackMetadataFailureCounts.removeAll(keepingCapacity: true)
        }
        let failureCount = playbackMetadataFailureCounts[identity] ?? 0
        // A playback range's window would be reset by the tag read's catalog
        // refresh, as a CUE track's would.
        guard TVPlaybackMetadataPolicy.supports(source.type),
              !song.isCueTrack, song.appliedPlaybackRange == nil, !song.isStreamDescriptor,
              playbackMetadataTaskIdentity != identity,
              failureCount < 3 else { return }

        let token = UUID()
        playbackMetadataTaskIdentity = identity
        playbackMetadataTaskToken = token
        playbackMetadataTask = Task(priority: .utility) { @MainActor [weak self] in
            await self?.runPlaybackMetadataRead(
                identity: identity,
                token: token,
                song: song,
                source: source,
                credential: credential,
                requestID: requestID
            )
        }
    }

    private func runPlaybackMetadataRead(
        identity: PlaybackMetadataIdentity,
        token: UUID,
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID
    ) async {
        defer {
            if playbackMetadataTaskToken == token {
                playbackMetadataTask = nil
                playbackMetadataTaskIdentity = nil
                playbackMetadataTaskToken = nil
            }
        }

        if await TVMetadataInspectionStore.shared.isCurrent(song) { return }

        while !Task.isCancelled {
            guard let store,
                  playbackMetadataTaskToken == token,
                  isCurrent(requestID, store: store),
                  store.source(id: source.id) == source,
                  store.library.song(id: identity.songID).map(PlaybackMetadataIdentity.init)
                    == identity else {
                return
            }

            let pool = TVMetadataReaderPool(source: source, credential: credential)
            let result = await TVMetadataEnricher.enrich(
                song: song,
                sidecars: SidecarDirectoryIndex<TVDirEntry>([]),
                using: pool
            )
            await pool.closeAll()

            guard !Task.isCancelled,
                  playbackMetadataTaskToken == token,
                  isCurrent(requestID, store: store),
                  store.source(id: source.id) == source,
                  let live = store.library.song(id: identity.songID),
                  PlaybackMetadataIdentity(live) == identity else {
                return
            }

            switch result.status {
            case .enriched:
                let updated = SongUserMetadataPolicy.preservingUserEdits(
                    from: live,
                    in: result.song
                )
                playbackMetadataFailureCounts[identity] = nil
                applyPlaybackMetadata(updated, requestID: requestID, store: store)
                await TVMetadataInspectionStore.shared.record(updated, complete: result.inspectionComplete)
                if let cached = await MetadataAssetStore.shared.cachedLyrics(
                    forSongID: updated.id
                ), !cached.isEmpty,
                   isCurrent(requestID, store: store) {
                    applyLoadedLyrics(cached, duration: updated.duration, forSongID: updated.id, store: store)
                }
                return
            case .cancelled:
                return
            case .failed, .timedOut:
                let failureCount = (playbackMetadataFailureCounts[identity] ?? 0) + 1
                playbackMetadataFailureCounts[identity] = failureCount
                guard let delay = PlaybackMetadataBackfillPolicy.retryDelay(
                    afterFailedAttempt: failureCount
                ) else {
                    plog(
                        "TV playback metadata read stopped after "
                            + "\(failureCount) attempts for '\(song.title)'"
                    )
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

    private func applyPlaybackMetadata(
        _ song: Song,
        requestID: UUID,
        store: TVStore
    ) {
        guard isCurrent(requestID, store: store),
              store.nowPlaying.songID == song.id else {
            return
        }
        store.library.replaceSongs([song])
        let artist = store.library.artistDisplayName(for: song)
            ?? song.artistName?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? PMString("ext.tv.unknownArtist")
        store.nowPlaying.coverRef = song.coverArtFileName
        store.nowPlaying.title = song.title
        store.nowPlaying.artist = artist
        store.nowPlaying.setAlbum(song.albumTitle ?? "", version: song.albumVersion)
        store.nowPlaying.albumID = song.albumID ?? ""
        store.nowPlaying.duration = song.duration
        store.nowPlaying.format = song.codecFormat.displayName
        store.nowPlaying.bitrate = song.bitRate ?? 0
        store.nowPlaying.sampleRate = Double(song.sampleRate ?? 0) / 1_000
        engine.updateCatalogMetadata(
            title: song.title,
            artist: artist,
            album: song.albumTitle ?? "",
            duration: song.duration
        )
    }

    private func playNonNative(
        song: Song, mediaKey: String? = nil, source: MusicSource, credential: SourceCredential?,
        ext: String, decoder: TVLocalDecoder, directStream: ResolvedStream? = nil,
        inspectWAVAfterDownload: Bool, requestID: UUID, startAt: Double, autoPlay: Bool
    ) async {
        guard let store else { return }
        var downloadedTempURL: URL?
        var handedOffToEngine = false
        defer {
            if let downloadedTempURL, !handedOffToEngine {
                _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(
                    downloadedTempURL, in: FileManager.default.temporaryDirectory
                )
            }
        }
        do {
            let tempURL: URL
            var decoder = decoder
            if let mediaKey, let parked = engine.takeParkedDecodedFile(for: mediaKey) {
                tempURL = parked.url
                decoder = parked.decoder
                downloadedTempURL = tempURL
                plog("🎬 TV play: reused decoded local file for '\(song.title)'")
            } else {
                tempURL = try await downloadToTemp(
                    song: song, source: source, credential: credential, ext: ext,
                    directStream: directStream, requestID: requestID, adoptsPrefetchedFile: true
                )
                downloadedTempURL = tempURL
                if inspectWAVAfterDownload {
                    decoder = try await decoderAfterWAVInspection(tempURL)
                }
            }
            try ensureCurrent(requestID, store: store)
            var technical: (sampleRate: Int?, bitRate: Int?, bitDepth: Int?)?
            if (song.sampleRate ?? 0) <= 0 || (song.bitRate ?? 0) <= 0 {
                technical = await Self.technicalInfo(ofDownloadedFile: tempURL)
                try ensureCurrent(requestID, store: store)
            }
            guard isCurrent(requestID, store: store) else { return }
            let displayArtistName = store.library.artistDisplayName(for: song) ?? ""
            // SFB starts rendering inside loadDecoded, before startPlayback.
            // Set its gain first so the opening samples have the same level.
            let gainSettings = TVReplayGainSettings.shared
            let initialGain = await initialReplayGain(for: song, requestID: requestID, url: tempURL)
            try ensureCurrent(requestID, store: store)
            engine.setReplayGain(enabled: gainSettings.enabled, volume: ReplayGainPolicy.linearGain(
                gainDB: initialGain.gain, peak: initialGain.peak, preampDB: gainSettings.preampDB
            ))
            try engine.loadDecoded(
                fileURL: tempURL, decoder: decoder, title: song.title, artist: displayArtistName,
                album: song.albumTitle ?? "", duration: song.duration,
                cueStartTime: song.cueStartTime, cueEndTime: song.cueEndTime,
                startAt: startAt, mediaKey: mediaKey
            )
            handedOffToEngine = true
            await finishLoadedPlayback(
                song: song, source: source, credential: credential, requestID: requestID,
                startAt: startAt, autoPlay: autoPlay, initialReplayGain: initialGain
            )
            if let technical {
                applyPlaybackTechnicalInfo(
                    sampleRate: technical.sampleRate, bitRate: technical.bitRate, bitDepth: technical.bitDepth,
                    songID: song.id, requestID: requestID, store: store
                )
            }
        } catch is CancellationError {
            return
        } catch let e as StreamResolveError {
            plog("🎬 TV play: non-native resolve FAILED — \(e)")
            guard isCurrent(requestID, store: store) else { return }
            let failure = await resolveFailureIssue(
                e, song: song, source: source, credential: credential, requestID: requestID
            )
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = failure
        } catch {
            plog("🎬 TV play: non-native download error — \(error)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .failed(Self.failureText(error))
        }
    }

    /// MKV/AVI/FLV 等 AVPlayer 打不开的 MV:整文件下载一次,改写成 MP4(跨播放缓存),
    /// 再把本地文件交给 AVPlayer。缓存命中时不连源、不下载。
    private func playConvertedMusicVideo(
        _ asset: PlaybackAsset,
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID,
        startAt: Double,
        autoPlay: Bool
    ) async {
        guard let store else { return }
        let identity: String
        if song.usesEmbeddedMusicVideo {
            let namespace = TVSourceAssetReader.cacheIdentity(source: source, credential: credential)
            identity = MusicVideoCompatibilityConverter.embeddedIdentity(song: song, namespace: namespace)
        } else {
            identity = MusicVideoCompatibilityConverter.identity(sourceID: source.id, path: asset.song.filePath,
                                                                 fileSize: asset.song.fileSize)
        }
        var downloadedURL: URL?
        let status = MusicVideoPreparationStatus.shared
        let songID = song.id
        defer {
            status.finish(songID: songID)
            if let downloadedURL {
                _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(
                    downloadedURL,
                    in: FileManager.default.temporaryDirectory
                )
            }
        }
        do {
            let playableURL: URL
            if let cached = await MusicVideoCompatibilityConverter.shared.cachedURL(identity: identity) {
                playableURL = cached
            } else {
                status.begin(songID: songID)
                plog("🎬 TV play: MV '\(asset.fileExtension)' → download and rewrite into MP4")
                let original = try await downloadToTemp(
                    song: asset.song,
                    source: source,
                    credential: credential,
                    ext: asset.fileExtension,
                    directStream: asset.directStream,
                    requestID: requestID
                )
                downloadedURL = original
                try ensureCurrent(requestID, store: store)
                playableURL = try await MusicVideoCompatibilityConverter.shared.playableURL(
                    for: original,
                    identity: identity,
                    progress: { fraction in
                        Task { @MainActor in status.update(songID: songID, fraction: fraction) }
                    }
                )
            }
            try ensureCurrent(requestID, store: store)
            let displayArtistName = store.library.artistDisplayName(for: song) ?? ""
            engine.load(url: playableURL,
                        headers: [:],
                        fileExtension: "mp4",
                        title: song.title,
                        artist: displayArtistName,
                        album: song.albumTitle ?? "",
                        duration: song.duration,
                        isVideo: true)
            await finishLoadedPlayback(
                song: song,
                source: source,
                credential: credential,
                requestID: requestID,
                startAt: startAt,
                autoPlay: autoPlay
            )
        } catch is CancellationError {
            return
        } catch let e as StreamResolveError {
            plog("🎬 TV play: MV resolve FAILED — \(e)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = issue(for: e, source: source)
        } catch {
            plog("🎬 TV play: MV rewrite error — \(error)")
            guard isCurrent(requestID, store: store) else { return }
            playbackIssue = .failed(Self.failureText(error))
        }
    }

    func karaokeAudioFile(for song: Song, requestID: UUID?) async throws -> KaraokeAudioFile {
        guard let store, store.currentSongID == song.id else { throw CancellationError() }
        if let requestID { try ensureCurrent(requestID, store: store) }
        guard let source = store.sourcesStore.source(id: song.sourceID), source.isEnabled, !source.isDeleted,
              !AppleMusicTVPlaybackPolicy.usesSystemPlayer(sourceType: source.type, sourceID: song.sourceID) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        if TVLocalTransferSource.isOwned(source), let local = try? TVLocalTransferSource.url(for: song.filePath) {
            return KaraokeAudioFile(url: local)
        }
        var asset = playbackAsset(for: song, preferMusicVideo: false)
        if song.isStreamDescriptor {
            guard let requestID else { throw CancellationError() }
            asset = try await resolveSTRMPlaybackAsset(asset, source: source, credential: credential, requestID: requestID)
        }
        let url = try await downloadToTemp(
            song: asset.song, source: source, credential: credential,
            ext: asset.fileExtension, directStream: asset.directStream, requestID: requestID
        )
        guard !Task.isCancelled, store.currentSongID == song.id else {
            _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(url, in: FileManager.default.temporaryDirectory)
            throw CancellationError()
        }
        return KaraokeAudioFile(url: url, removeAfterDecoding: true)
    }

    /// 串烧找高潮用:把下一段的整首歌下载到 tmp,交给 `read` 读完就删。电视不留播放过的音频,
    /// 只有这样才读得到整首。AVFoundation 打不开的格式(APE、OGG 这类)不下载,那段就用歌词或估算的位置。
    func readingMedleyAnalysisFile<Value: Sendable>(
        for song: Song,
        _ read: @escaping @Sendable (URL) throws -> Value
    ) async -> Value? {
        guard let store,
              let source = store.sourcesStore.source(id: song.sourceID), source.isEnabled, !source.isDeleted,
              !AppleMusicTVPlaybackPolicy.usesSystemPlayer(sourceType: source.type, sourceID: song.sourceID),
              !song.isStreamDescriptor else { return nil }
        let asset = playbackAsset(for: song, preferMusicVideo: false)
        guard !asset.isVideo,
              Self.medleyAnalysisExtensions.contains(asset.fileExtension.lowercased()) else { return nil }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        let url: URL
        do {
            url = try await downloadToTemp(
                song: asset.song, source: source, credential: credential,
                ext: asset.fileExtension, directStream: asset.directStream, requestID: nil
            )
        } catch {
            if !(error is CancellationError) {
                plog("🎛️ TV medley highlight: download failed for '\(song.title)': \(error.localizedDescription)")
            }
            return nil
        }
        defer {
            _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(url, in: FileManager.default.temporaryDirectory)
        }
        return try? await Task.detached(priority: .utility) { try read(url) }.value
    }

    private static let medleyAnalysisExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "mp4", "aac", "alac", "flac", "wav", "aif", "aiff", "aifc", "caf",
    ]

    /// 把整文件下载到 tmp:协议源走 reader 分块落盘,HTTP 源走 resolve + URLSession。
    /// `requestID` 为 nil 时是给下一首做的预取:不绑定当前播放请求,只响应取消。
    private func downloadToTemp(song: Song, source: MusicSource,
                              credential: SourceCredential?, ext: String,
                              directStream: ResolvedStream? = nil,
                              requestID: UUID?,
                              adoptsPrefetchedFile: Bool = false) async throws -> URL {
        guard let store else { throw CancellationError() }
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
        let tmp = TVDecodedTemporaryFilePolicy.makeURL(
            in: temporaryDirectory,
            fileExtension: song.isSACDTrack ? "dff" : (song.isoAudioTrack?.format.rawValue ?? ext)
        )
        var shouldKeepFile = false
        defer {
            if !shouldKeepFile {
                _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(
                    tmp,
                    in: temporaryDirectory,
                    fileManager: fileManager
                )
            }
        }
        func ensureWanted() throws {
            if let requestID {
                try ensureCurrent(requestID, store: store)
            } else {
                try Task.checkCancellation()
            }
        }
        if let track = song.isoAudioTrack {
            let pool = TVMetadataReaderPool(source: source, credential: credential)
            do {
                let reader = try await pool.reader(path: song.filePath, size: song.fileSize)
                let size = try await reader.contentLength()
                let budget = await Self.decodedDownloadBudget(in: temporaryDirectory)
                guard track.byteCount <= (Int64.max - 104) / 2 else { throw DiscImageFileSystem.Failure.excessiveSize }
                try Self.validateDownloadSize(track.byteCount * 2 + 104, budget: budget)
                try await ISOAudioReader.extract(track: track, size: size, to: tmp) { offset, length in
                    try await reader.read(offset: offset, length: length)
                }
                await pool.closeAll()
                try ensureWanted()
                shouldKeepFile = true
                return tmp
            } catch {
                await pool.closeAll()
                throw error
            }
        }
        if song.isSACDTrack, let number = song.sacdTrackNumber {
            let pool = TVMetadataReaderPool(source: source, credential: credential)
            do {
                let reader = try await pool.reader(path: song.filePath, size: song.fileSize)
                let size = try await reader.contentLength()
                let disc = try await SACDISOReader.open(size: size) { offset, length in
                    try await reader.read(offset: offset, length: length)
                }
                guard let track = disc.tracks.first(where: { $0.number == number }) else {
                    throw SACDISOReader.Failure.missingTrack
                }
                let budget = await Self.decodedDownloadBudget(in: temporaryDirectory)
                try Self.validateDownloadSize(Int64(track.sectorCount) * 2048 + Int64(track.frameCount) * 24 + 1024, budget: budget)
                try await SACDISOReader.extract(disc: disc, trackNumber: number, to: tmp) { offset, length in
                    try await reader.read(offset: offset, length: length)
                }
                await pool.closeAll()
                try ensureWanted()
                shouldKeepFile = true
                return tmp
            } catch {
                await pool.closeAll()
                throw error
            }
        }
        // 上一首播放时已经把这首整份取好了:直接接过来,不再下载。
        if adoptsPrefetchedFile, directStream == nil,
           let prefetched = await TVPlaybackPrefetchStore.shared.completeFileForPlayback(
               key: TVPlaybackPrefetchStore.key(for: song)
           ) {
            try ensureWanted()
            let size = ((try? fileManager.attributesOfItem(atPath: prefetched.path))?[.size] as? Int64) ?? 0
            if size > 0, song.fileSize <= 0 || size == song.fileSize {
                try fileManager.moveItem(at: prefetched, to: tmp)
                shouldKeepFile = true
                plog("🎬 TV play: using prefetched complete file for '\(song.title)'")
                return tmp
            }
            _ = try? TVDecodedTemporaryFilePolicy.removeIfManaged(prefetched, in: temporaryDirectory)
        }
        let initialBudget = await Self.decodedDownloadBudget(in: temporaryDirectory)
        if song.fileSize > 0 {
            try Self.validateDownloadSize(song.fileSize, budget: initialBudget)
        }
        if let directStream {
            var request = URLRequest(url: directStream.url)
            for (key, value) in directStream.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            let (downloadedURL, response) = try await downloadDecodedRequest(
                request, source: source, budget: initialBudget, requestID: requestID
            )
            defer { try? FileManager.default.removeItem(at: downloadedURL) }
            try ensureWanted()
            if let http = response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                throw StreamResolveError.badServerResponse(http.statusCode)
            }
            try await Self.validateDownloadedFile(
                downloadedURL,
                response: response,
                initialBudget: initialBudget
            )
            try FileManager.default.moveItem(at: downloadedURL, to: tmp)
            shouldKeepFile = true
            return tmp
        }
        if let reader = Self.makeDirectReader(source: source, song: song, credential: credential) {
            do {
                let total = try await reader.contentLength()
                try ensureWanted()
                guard ExactChunkedDownloadPolicy.contentLengthIsValid(total), total > 0 else {
                    throw TVDecodedDownloadError.invalidContentLength(total)
                }
                try Self.validateDownloadSize(total, budget: initialBudget)
                let writer = try TVDecodedFileWriter(url: tmp)
                do {
                    var offset: Int64 = 0
                    let chunk: Int64 = 1 << 20
                    while offset < total {
                        try Task.checkCancellation()
                        let len = min(chunk, total - offset)
                        let data = try await reader.read(offset: offset, length: len)
                        try ensureWanted()
                        switch ExactChunkedDownloadPolicy.chunkDecision(
                            requestedLength: len,
                            receivedLength: data.count
                        ) {
                        case .append:
                            break
                        case .rejectEmpty:
                            throw TVDecodedDownloadError.incomplete(expected: total, actual: offset)
                        case .rejectOversized:
                            throw TVDecodedDownloadError.oversizedChunk(
                                requested: len,
                                actual: data.count
                            )
                        }
                        try await writer.append(data)
                        offset += Int64(data.count)
                        if requestID != nil {
                            engine.downloadProgress = Double(offset) / Double(total)
                        }
                    }
                    guard ExactChunkedDownloadPolicy.isComplete(
                        expectedLength: total,
                        writtenLength: offset
                    ) else {
                        throw TVDecodedDownloadError.incomplete(expected: total, actual: offset)
                    }
                    try await writer.close()
                } catch {
                    try? await writer.close()
                    throw error
                }
                await reader.close()
                shouldKeepFile = true
                return tmp
            } catch {
                await reader.close()
                throw error
            }
        }
        // HTTP 源:解析成 URL + 头,整文件下载。
        let resolved: ResolvedStream
        if let requestID {
            resolved = try await resolveStream(
                song: song, source: source, credential: credential, requestID: requestID, retried: false
            )
        } else {
            resolved = try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ plog($0) }) {
                try await registry.resolve(for: song, source: source, credential: credential)
            }
        }
        try ensureWanted()
        var req = URLRequest(url: resolved.url)
        for (k, v) in resolved.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (downloadedURL, response) = try await downloadDecodedRequest(
            req, source: source, budget: initialBudget, requestID: requestID
        )
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        try ensureWanted()
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw StreamResolveError.badServerResponse(http.statusCode)
        }
        try await Self.validateDownloadedFile(downloadedURL, response: response, initialBudget: initialBudget)
        try FileManager.default.moveItem(at: downloadedURL, to: tmp)
        shouldKeepFile = true
        return tmp
    }

    /// The whole-file download a non-native format needs before it can play.
    /// It runs on the request timeout, so a network that drops mid-download
    /// used to leave the spinner up for a minute; stop it once the device has
    /// been offline for a few seconds and report that.
    private func downloadDecodedRequest(
        _ request: URLRequest, source: MusicSource, budget: Int64, requestID: UUID?
    ) async throws -> (URL, URLResponse) {
        let wentOffline = TVOfflineFlag()
        let download = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let (url, response) = try await self.performDecodedDownload(
                request, source: source, budget: budget, requestID: requestID
            )
            return TVDecodedDownloadResult(url: url, response: response)
        }
        let watcher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if let since = NetworkPathState.unavailableSince,
                   ProcessInfo.processInfo.systemUptime - since
                    >= RemoteReadFailurePolicy.sustainedOfflineInterval {
                    wentOffline.set()
                    download.cancel()
                    return
                }
            }
        }
        defer { watcher.cancel() }
        do {
            let result = try await withTaskCancellationHandler {
                try await download.value
            } onCancel: {
                download.cancel()
            }
            return (result.url, result.response)
        } catch {
            if wentOffline.isSet {
                plog("📺 TV play: whole-file download stopped, no network")
                throw URLError(.notConnectedToInternet)
            }
            throw error
        }
    }

    private func performDecodedDownload(
        _ request: URLRequest, source: MusicSource, budget: Int64, requestID: UUID?
    ) async throws -> (URL, URLResponse) {
        guard store != nil else { throw CancellationError() }
        guard let url = request.url else { throw URLError(.badURL) }
        if StreamResolverHTTPTransport.requiresPlainHTTPTransport(url) {
            return try await StreamResolverHTTPTransport.download(
                for: request, session: Self.lyricsSession, maximumBytes: budget,
                redirectMode: source.type == .fnMusic ? .fnMusic : .safe
            )
        }
        let observer = TVDecodedDownloadObserver { [weak self, weak store] fraction in
            Task { @MainActor in
                guard let requestID, let self, let store,
                      self.isCurrent(requestID, store: store) else { return }
                self.engine.downloadProgress = fraction
            }
        }
        return try await Self.lyricsSession.download(for: request, delegate: observer)
    }

    private nonisolated static func decodedDownloadBudget(in directory: URL) async -> Int64 {
        let available: Int64? = await Task.detached(priority: .utility) {
            guard let capacity = try? directory.resourceValues(
                forKeys: [.volumeAvailableCapacityKey]
            ).volumeAvailableCapacity else {
                return nil
            }
            return Int64(capacity)
        }.value
        return TVDecodedDownloadStoragePolicy.writableBudget(availableCapacity: available)
    }

    private nonisolated static func validateDownloadSize(
        _ size: Int64,
        budget: Int64
    ) throws {
        guard TVDecodedDownloadStoragePolicy.accepts(
            contentLength: size,
            writableBudget: budget
        ) else {
            throw TVDecodedDownloadError.insufficientStorage(
                required: max(0, size),
                available: max(0, budget)
            )
        }
    }

    private nonisolated static func validateDownloadedFile(
        _ fileURL: URL,
        response: URLResponse,
        initialBudget: Int64
    ) async throws {
        let actual: Int64 = try await Task.detached(priority: .utility) {
            let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
            return Int64(values.fileSize ?? -1)
        }.value
        guard actual > 0 else {
            throw TVDecodedDownloadError.invalidContentLength(actual)
        }
        try validateDownloadSize(actual, budget: initialBudget)
        let expected = response.expectedContentLength
        if expected > 0, expected != actual {
            throw TVDecodedDownloadError.incomplete(expected: expected, actual: actual)
        }
    }

    /// 整曲下载下来的本地文件读采样率/位深/码率。码率读不出时按文件大小与时长折算。
    private nonisolated static func technicalInfo(
        ofDownloadedFile fileURL: URL
    ) async -> (sampleRate: Int?, bitRate: Int?, bitDepth: Int?) {
        let metadata = await FileMetadataReader.read(from: fileURL)
        var bitRate = metadata.bitRate
        if (bitRate ?? 0) <= 0,
           let duration = metadata.duration, duration.isFinite, duration > 0,
           let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            let kbps = (Double(size) * 8 / duration / 1_000).rounded()
            if kbps.isFinite, kbps > 0, kbps < Double(Int.max) { bitRate = Int(kbps) }
        }
        return (metadata.sampleRate, bitRate, metadata.bitDepth)
    }

    /// 曲库记录缺采样率/码率时(旧记录、扫描时不读标签的源),用播放时已经拿到的字节补上:
    /// WAV 探测读到的文件头,或整曲下载后的本地文件。只补缺的技术字段,标签一概不动。
    private func applyPlaybackTechnicalInfo(
        sampleRate: Int?,
        bitRate: Int?,
        bitDepth: Int?,
        songID: String,
        requestID: UUID,
        store: TVStore
    ) {
        guard isCurrent(requestID, store: store),
              let live = store.library.song(id: songID) else { return }
        var updated = live
        if (updated.sampleRate ?? 0) <= 0, let sampleRate, sampleRate > 0 {
            updated.sampleRate = sampleRate
        }
        if (updated.bitRate ?? 0) <= 0, let bitRate, bitRate > 0 {
            updated.bitRate = bitRate
        }
        if (updated.bitDepth ?? 0) <= 0, let bitDepth, bitDepth > 0 {
            updated.bitDepth = bitDepth
        }
        if updated.sampleRate != live.sampleRate
            || updated.bitRate != live.bitRate
            || updated.bitDepth != live.bitDepth {
            store.library.replaceSongs([updated])
        }
        guard store.nowPlaying.songID == songID else { return }
        if store.nowPlaying.bitrate <= 0, let rate = updated.bitRate, rate > 0 {
            store.nowPlaying.bitrate = rate
        }
        if store.nowPlaying.sampleRate <= 0, let rate = updated.sampleRate, rate > 0 {
            store.nowPlaying.sampleRate = Double(rate) / 1_000
        }
    }

    /// 文件保持 `.wav` 名:FFmpeg 桥接层只在 `.wav` 文件里找 DTS 载体并强制走 DTS 解复用。
    private func decoderAfterWAVInspection(_ fileURL: URL) async throws -> TVLocalDecoder {
        let signature = try await Task.detached(priority: .userInitiated) {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 4 * 1_024 * 1_024) ?? Data()
            return AudioFileSignaturePolicy.inspect(data)
        }.value
        return TVPlaybackFormatRoutingPolicy.decoderAfterWAVInspection(signature)
    }

    // MARK: 预取接下来的歌

    /// A seed prefetched for `song`, if it still describes the same bytes.
    nonisolated static func playbackSeed(for song: Song) -> TVPlaybackSeed? {
        guard let seed = TVPlaybackPrefetchStore.shared.seed(
            for: TVPlaybackPrefetchStore.key(for: song)
        ), song.fileSize <= 0 || seed.totalLength == song.fileSize else { return nil }
        plog("🎬 TV play: using prefetched head \(seed.head.count / 1024)KB for '\(song.title)'")
        return seed
    }

    /// Prefetches the songs queued after the current one, strictly in order
    /// (`songs[0]` is the next song). The next song gets about twenty
    /// seconds of head, later songs just enough to open the file; a next
    /// song the TV can only decode from a local copy is downloaded whole.
    /// Every HTTP response is bounded, so a server that ignores `Range`
    /// costs one chunk and ends the seed. The next song's stream is kept
    /// resolved (see `PreparedStream`).
    func prefetchUpcoming(_ songs: [Song]) async {
        scheduleReplayGainAnalysis()
        let nextSongKey = songs.first.map(TVPlaybackPrefetchStore.key(for:))
        let activeMediaKey = store?.currentSongID
            .flatMap { store?.playableSong(id: $0) }
            .flatMap { TVLoadedMediaIdentity.key(for: $0) }
        for (rank, song) in songs.enumerated() {
            guard !Task.isCancelled, let store else { return }
            guard let source = store.sourcesStore.source(id: song.sourceID) else { continue }
            if AppleMusicTVPlaybackPolicy.usesSystemPlayer(sourceType: source.type, sourceID: song.sourceID) {
                continue
            }
            // 本机接收的文件本来就在电视上。FTP 每首预取用自己的一条控制连接,预取完就关。
            guard source.type != .local,
                  !song.isStreamDescriptor, !song.isDiscImageTrack else { continue }
            let songMediaKey = TVLoadedMediaIdentity.key(for: song)
            if let activeMediaKey, songMediaKey == activeMediaKey { continue }
            let asset = playbackAsset(for: song, preferMusicVideo: store.isMusicVideoModeEnabled)
            guard !asset.isVideo, asset.directStream == nil else { continue }
            let format = AudioFormat.from(fileExtension: asset.fileExtension) ?? song.fileFormat
            let cachedWAVOutcome = format == .wav
                ? songMediaKey.flatMap { RemoteWAVProbeCache.shared.entry(for: $0)?.outcome }
                : nil
            // WAV 要先探测里面是 PCM 还是 DTS 才知道怎么播, 已知探测结果时才预取。
            if format == .wav, cachedWAVOutcome == nil { continue }
            let delivery = TVPlaybackFormatRoutingPolicy.delivery(
                for: format, isVideo: false,
                serverTranscodesWMA: format == .wma && source.type.isSubsonicFamily,
                wavProbeOutcome: cachedWAVOutcome
            )
            let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
            let key = TVPlaybackPrefetchStore.key(for: song)

            if case .decodedTemporaryFile(let ext, _, _) = delivery {
                guard UpcomingPlaybackPrefetchPolicy.allowsCompleteFile(rank: rank, kind: .original) else {
                    continue
                }
                plog("⏩ TV prefetch: complete file for '\(song.title)'")
                TVPlaybackPrefetchStore.shared.startCompleteFileDownload(for: key) { [weak self] in
                    guard let self else { return nil }
                    do {
                        return try await self.downloadToTemp(
                            song: song,
                            source: source,
                            credential: credential,
                            ext: ext,
                            requestID: nil
                        )
                    } catch {
                        if !(error is CancellationError) {
                            plog("⚠️ TV prefetch: complete file failed for '\(song.title)': \(error.localizedDescription)")
                        }
                        return nil
                    }
                }
                continue
            }

            let seedIsComplete = TVPlaybackPrefetchStore.shared.seed(for: key).map {
                Self.seedHoldsTargets($0, rank: rank, duration: song.duration)
            } ?? false
            // The next song's stream is resolved even when its seed is already
            // complete: what starting it saves is the resolve, not the bytes.
            guard !seedIsComplete || rank == 0 else { continue }
            let reader = Self.makeDirectReader(source: source, song: song, credential: credential)
            defer {
                if let reader { Task { await reader.close() } }
            }
            var nextSongStream: ResolvedStream?
            if reader == nil, rank == 0, Self.allowsPreparedStart(song) {
                nextSongStream = await prepareStream(
                    for: song,
                    source: source,
                    credential: credential,
                    reuseAge: Self.preparedStreamMaximumAge(for: source.type)
                )
                guard !Task.isCancelled else { return }
                // The failure is logged; a second resolve for the seed would fail the same way.
                guard nextSongStream != nil else { continue }
            }
            guard !seedIsComplete else { continue }
            do {
                if let reader {
                    let knownLength = song.fileSize > 0 ? song.fileSize : try await reader.contentLength()
                    try await seedUpcomingSong(song, rank: rank, key: key, nextSongKey: nextSongKey) { offset, length in
                        var data = Data()
                        while Int64(data.count) < length {
                            let chunk = try await reader.read(
                                offset: offset + Int64(data.count),
                                length: length - Int64(data.count)
                            )
                            guard !chunk.isEmpty else { break }
                            data.append(chunk)
                        }
                        return TVPrefetchHTTPRangeReader.Response(
                            data: data,
                            totalLength: knownLength,
                            contentTypeIdentifier: nil
                        )
                    }
                } else {
                    let resolved: ResolvedStream
                    if let nextSongStream {
                        resolved = nextSongStream
                    } else {
                        resolved = try await registry.resolve(for: song, source: source, credential: credential)
                    }
                    let sourceID = source.id
                    try await seedUpcomingSong(song, rank: rank, key: key, nextSongKey: nextSongKey) { offset, length in
                        try await TVPrefetchHTTPRangeReader.fetch(
                            resolved,
                            offset: offset,
                            length: length,
                            sourceID: sourceID
                        )
                    }
                }
            } catch {
                if error is CancellationError || Task.isCancelled { return }
                plog("⚠️ TV prefetch failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    /// The next song's stream, resolved while the current song plays: when
    /// the prefetch reaches it, and again shortly before the current song
    /// ends. Starting the next song then waits for neither the connection
    /// check nor, on a cloud drive, a freshly minted download link. `play`
    /// takes it once, and only while nothing it was resolved under (the file,
    /// the source's settings and credentials, the network path, the source's
    /// session) has changed.
    private struct PreparedStream {
        let identity: PreparedPlaybackStartPolicy.Identity
        let lastModified: Date?
        let source: MusicSource
        let credential: SourceCredential?
        let resolution: StreamResolverRegistry.PreparedResolution
        let resolvedAt: TimeInterval
    }

    /// Links that carry a signature or a login session (cloud drives,
    /// presigned S3, NAS web APIs, the iPhone relay) can lapse within minutes
    /// of being minted. A prepared one is used only while it is this fresh,
    /// so the song still has most of the link's life ahead of it; an expired
    /// one still recovers through the playback failure path.
    private static let signedLinkPreparedMaximumAge: TimeInterval = 3 * 60

    private static func preparedStreamMaximumAge(for type: MusicSourceType) -> TimeInterval {
        switch type {
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace, .webdav, .infiniCloud, .upnp, .jellyfin, .emby, .plex:
            // Built from the saved credentials, and good for as long as they are.
            return PreparedPlaybackStartPolicy.maximumAge
        default:
            return signedLinkPreparedMaximumAge
        }
    }

    /// Age past which the refresh near the end of the current song resolves
    /// the next one again: a signed link is minted afresh for its start, a
    /// stable URL only once it nears its limit.
    private static func preparedStreamRefreshAge(for type: MusicSourceType) -> TimeInterval {
        let maximum = preparedStreamMaximumAge(for: type)
        return maximum > signedLinkPreparedMaximumAge ? maximum - 60 : 30
    }

    /// CUE tracks and playback ranges start mid-file; a stream descriptor is
    /// resolved to another file first.
    nonisolated private static func allowsPreparedStart(_ song: Song) -> Bool {
        song.cueStartTime == nil && song.cueEndTime == nil
            && song.appliedPlaybackRange == nil && !song.isStreamDescriptor
    }

    private func preparedVerdict(
        _ prepared: PreparedStream,
        for song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> (verdict: PreparedPlaybackStartPolicy.Verdict, age: TimeInterval) {
        let age = ProcessInfo.processInfo.systemUptime - prepared.resolvedAt
        guard prepared.source == source,
              prepared.credential == credential,
              prepared.lastModified == song.lastModified else {
            return (.discard("source or file changed"), age)
        }
        guard age <= Self.preparedStreamMaximumAge(for: source.type) else {
            return (.discard("expired"), age)
        }
        let routeGeneration = await registry.routeGeneration()
        let sessionEpoch = await registry.sessionEpoch(for: source.id)
        let verdict = PreparedPlaybackStartPolicy.verdict(
            prepared: prepared.identity,
            requested: PreparedPlaybackStartPolicy.Identity(song),
            preparedNetworkGeneration: prepared.resolution.routeGeneration,
            currentNetworkGeneration: routeGeneration,
            streamEpochIsCurrent: prepared.resolution.sessionEpoch == sessionEpoch,
            // The TV has no audio cache setting for the stream to depend on.
            preparedWithAudioCache: false,
            audioCacheEnabled: false,
            age: age
        )
        return (verdict, age)
    }

    /// Hands `play` the stream prepared for `song`, once; nil when none was
    /// prepared for it or something it was resolved under has changed.
    private func takePreparedStream(
        for song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> ResolvedStream? {
        guard let prepared = preparedStream, prepared.identity.songID == song.id else { return nil }
        preparedStream = nil
        guard Self.allowsPreparedStart(song) else { return nil }
        let (verdict, age) = await preparedVerdict(prepared, for: song, source: source, credential: credential)
        if case .discard(let reason) = verdict {
            plog("🎬 TV play: prepared stream for '\(song.title)' not used — \(reason)")
            return nil
        }
        plog("🎬 TV play: using prepared stream for '\(song.title)' (resolved \(Int(age))s ago)")
        return prepared.resolution.stream
    }

    /// Resolves `song`'s stream ahead of its start, or keeps the one already
    /// prepared for it while that is current and younger than `reuseAge`.
    @discardableResult
    private func prepareStream(
        for song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        reuseAge: TimeInterval
    ) async -> ResolvedStream? {
        guard Self.allowsPreparedStart(song) else { return nil }
        if let prepared = preparedStream, prepared.identity.songID == song.id {
            let (verdict, age) = await preparedVerdict(prepared, for: song, source: source, credential: credential)
            if verdict == .adopt, age <= reuseAge { return prepared.resolution.stream }
        }
        do {
            let resolution = try await registry.resolveForPreparation(
                for: song,
                source: source,
                credential: credential
            )
            // A track change cancels the prefetch; what it resolved belongs
            // to a queue position that has moved on.
            try Task.checkCancellation()
            preparedStream = PreparedStream(
                identity: PreparedPlaybackStartPolicy.Identity(song),
                lastModified: song.lastModified,
                source: source,
                credential: credential,
                resolution: resolution,
                resolvedAt: ProcessInfo.processInfo.systemUptime
            )
            return resolution.stream
        } catch {
            if !(error is CancellationError), !Task.isCancelled {
                plog("⚠️ TV prefetch: could not resolve the stream for '\(song.title)': \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// Shortly before the current song ends: resolves the next song again
    /// if what was prepared for it has aged (a signed link is minted afresh)
    /// or no longer holds. Songs the prefetch did not prepare are left alone;
    /// it already decided they do not start from a resolved stream.
    func refreshPreparedStream(for song: Song) async {
        guard let store, let prepared = preparedStream,
              prepared.identity == PreparedPlaybackStartPolicy.Identity(song),
              let source = store.sourcesStore.source(id: song.sourceID) else { return }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        let refreshAge = Self.preparedStreamRefreshAge(for: source.type)
        let (verdict, age) = await preparedVerdict(prepared, for: song, source: source, credential: credential)
        guard verdict != .adopt || age > refreshAge else { return }
        plog("⏩ TV prefetch: resolving '\(song.title)' again before it starts")
        await prepareStream(for: song, source: source, credential: credential, reuseAge: refreshAge)
    }

    /// Drops the prepared stream unless it is for `song`, the song that is
    /// still next after a queue, shuffle or repeat change.
    func discardPreparedStream(keeping song: Song?) {
        guard let prepared = preparedStream else { return }
        if let song, prepared.identity == PreparedPlaybackStartPolicy.Identity(song),
           prepared.lastModified == song.lastModified {
            return
        }
        preparedStream = nil
    }

    private nonisolated static let seedChunkBytes: Int64 = 1 << 20
    private nonisolated static let seedTailBytes: Int64 = 256 * 1024

    struct SeedTargets {
        var layout: AudioPayloadLayout
        /// Head sized from the top of the file, before leading metadata.
        var audioHead: Int64
        var head: Int64
        var tail: Int64
    }

    /// What a seed for the song at `rank` should hold once `head` (its first
    /// bytes) is known. Tags and cover art in front of the audio do not count
    /// toward the head, so the decoder still finds its first seconds of audio
    /// there; an MP4 whose index follows the audio keeps that index in the
    /// tail, since AVPlayer reads it before the first sample.
    nonisolated static func seedTargets(
        head: Data,
        totalLength: Int64,
        rank: Int,
        duration: TimeInterval
    ) -> SeedTargets {
        // Metadata past the policy's limit is not reached past anyway, so the
        // parse never needs more than that much of a long head.
        let parsed = head.prefix(Int(UpcomingPlaybackPrefetchPolicy.maximumLeadingMetadataBytes + seedChunkBytes))
        let layout = AudioPayloadLayout.locate(head: parsed, fileSize: totalLength)
        let audioHead = UpcomingPlaybackPrefetchPolicy.headByteCount(
            rank: rank,
            fileSize: totalLength,
            duration: duration,
            chunkSize: seedChunkBytes
        )
        let headTarget = UpcomingPlaybackPrefetchPolicy.seedHeadByteCount(
            headByteCount: audioHead,
            layout: layout,
            fileSize: totalLength,
            chunkSize: seedChunkBytes
        )
        let tailTarget = UpcomingPlaybackPrefetchPolicy.seedTailByteCount(
            defaultTail: seedTailBytes,
            headByteCount: max(headTarget, Int64(head.count)),
            layout: layout,
            fileSize: totalLength
        )
        return SeedTargets(layout: layout, audioHead: audioHead, head: headTarget, tail: tailTarget)
    }

    nonisolated static func seedHoldsTargets(_ seed: TVPlaybackSeed, rank: Int, duration: TimeInterval) -> Bool {
        let targets = seedTargets(head: seed.head, totalLength: seed.totalLength, rank: rank, duration: duration)
        return Int64(seed.head.count) >= targets.head
            && (Int64(seed.tail.count) >= targets.tail || Int64(seed.head.count) >= seed.totalLength)
    }

    private func seedUpcomingSong(
        _ song: Song,
        rank: Int,
        key: String,
        nextSongKey: String?,
        read: (Int64, Int64) async throws -> TVPrefetchHTTPRangeReader.Response
    ) async throws {
        let chunk = Self.seedChunkBytes
        var head: Data
        var tail = Data()
        var total: Int64
        var contentType: String?
        if let existing = TVPlaybackPrefetchStore.shared.seed(for: key) {
            head = existing.head
            tail = existing.tail
            total = existing.totalLength
            contentType = existing.contentTypeIdentifier
        } else {
            let first = try await read(0, song.fileSize > 0 ? min(chunk, song.fileSize) : chunk)
            head = first.data
            total = first.totalLength
            contentType = first.contentTypeIdentifier
        }
        guard total > 0, !head.isEmpty,
              song.fileSize <= 0 || total == song.fileSize else { return }
        var targets = Self.seedTargets(head: head, totalLength: total, rank: rank, duration: song.duration)
        guard Int64(head.count) < targets.head || Int64(tail.count) < targets.tail else { return }
        if targets.head > targets.audioHead {
            plog("⏩ TV prefetch: '\(song.title)' has large tags or cover art before the audio; head grows to \(targets.head / 1024)KB")
        }
        // Trims a tail the head has grown into, or reads the part of the
        // tail still missing in front of the bytes already held.
        func fitTail(to wanted: Int64) async throws {
            if Int64(tail.count) > wanted {
                tail = Data(tail.suffix(Int(wanted)))
            } else if Int64(tail.count) < wanted {
                let missing = wanted - Int64(tail.count)
                let front = try await read(total - wanted, missing)
                guard Int64(front.data.count) == missing, front.totalLength == total else { return }
                tail = front.data + tail
            }
        }
        try await fitTail(to: targets.tail)
        try Task.checkCancellation()
        func publish() {
            TVPlaybackPrefetchStore.shared.store(
                TVPlaybackSeed(head: head, tail: tail, totalLength: total, contentTypeIdentifier: contentType),
                for: key,
                nextSongKey: nextSongKey
            )
        }
        publish()
        while Int64(head.count) < targets.head {
            try Task.checkCancellation()
            let next = try await read(Int64(head.count), min(chunk, targets.head - Int64(head.count)))
            guard !next.data.isEmpty, next.totalLength == total else { break }
            head.append(next.data)
            // The metadata ran past what had been read; now that more of it
            // is here, the audio may turn out to start later still.
            if case .beyond = targets.layout.audioStart {
                let grown = Self.seedTargets(head: head, totalLength: total, rank: rank, duration: song.duration)
                targets.layout = grown.layout
                targets.head = max(targets.head, grown.head)
            }
        }
        let finalTail = Self.seedTargets(head: head, totalLength: total, rank: rank, duration: song.duration).tail
        if finalTail != Int64(tail.count) {
            try Task.checkCancellation()
            try await fitTail(to: finalTail)
        }
        publish()
        plog("⏩ TV prefetch: '\(song.title)' head=\(head.count / 1024)KB tail=\(tail.count / 1024)KB")
    }

    /// 按源类型构造直连协议读取器(非 HTTP)。返回 nil 表示该类型不直连(走 resolveStream)。
    /// 随各协议读取器接通逐步扩充。
    nonisolated static func makeDirectReader(source: MusicSource, song: Song,
                                             credential: SourceCredential?) -> ByteRangeReader? {
        makeDirectReader(
            source: source,
            filePath: song.filePath,
            credential: credential,
            knownLength: song.fileSize > 0 ? song.fileSize : nil
        )
    }

    nonisolated static func makeDirectReader(
        source: MusicSource, filePath: String, credential: SourceCredential?, knownLength: Int64? = nil
    ) -> ByteRangeReader? {
        if source.usesConnectionRoutes {
            let candidates = source.connectionCandidates.compactMap { candidate -> TVRoutedByteRangeReaderCandidate? in
                if candidate.kind == .palveniConnect {
                    return palveniConnectReaderCandidate(
                        candidate, source: source, filePath: filePath, credential: credential, knownLength: knownLength
                    )
                }
                let routedSource = source.applyingConnectionCandidate(candidate)
                guard let reader = makeSingleDirectReader(
                    source: routedSource, filePath: filePath, credential: credential, knownLength: knownLength
                ) else { return nil }
                return TVRoutedByteRangeReaderCandidate(kind: candidate.kind, endpoint: candidate.endpoint, reader: reader)
            }
            guard !candidates.isEmpty else { return nil }
            return TVRoutedByteRangeReader(sourceID: source.id, candidates: candidates)
        }
        return makeSingleDirectReader(source: source, filePath: filePath, credential: credential, knownLength: knownLength)
    }

    nonisolated static func makeSingleDirectReader(
        source: MusicSource, filePath: String, credential: SourceCredential?, knownLength: Int64? = nil
    ) -> ByteRangeReader? {
        switch source.type {
        case .local where TVLocalTransferSource.isOwned(source): return TVLocalByteRangeReader(filePath: filePath)
        case .smb: return SMBByteReader(source: source, filePath: filePath, credential: credential)
        case .nfs: return NFSByteReader(source: source, filePath: filePath)
        case .ftp: return FTPByteReader(source: source, filePath: filePath, credential: credential)
        case .sftp:
            guard let connector = TVSFTPConnectorFactory.make(source: source, credential: credential) else { return nil }
            return TVConnectorByteReader(connector: connector, filePath: filePath, knownLength: knownLength)
        default: return nil
        }
    }

    /// 会话过期(.authFailed)时清掉会话并重试一次;OAuth 云盘源在解析器内已尝试过刷新,外层先拉取同步凭据包,只在拿到新凭据时重试。
    private func resolveStream(song: Song, source: MusicSource, credential: SourceCredential?,
                              requestID: UUID, retried: Bool) async throws -> ResolvedStream {
        guard let store else { throw CancellationError() }
        do {
            let resolved = try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ plog($0) }) {
                try await registry.resolve(for: song, source: source, credential: credential)
            }
            try ensureCurrent(requestID, store: store)
            return resolved
        } catch let error as StreamResolveError where !retried {
            try ensureCurrent(requestID, store: store)
            if CloudPlaybackCredentialRecoveryPolicy.shouldPullSyncedCredentials(for: error, sourceType: source.type) {
                let refreshed = await TVCloudCredentialRecovery.credentialForRetry(source: source, store: store)
                try ensureCurrent(requestID, store: store)
                guard CloudPlaybackCredentialRecoveryPolicy.shouldRetryAfterCredentialPull(
                    for: error, previous: credential, refreshed: refreshed
                ) else { throw error }
                await registry.invalidateSession(for: source)
                try ensureCurrent(requestID, store: store)
                return try await resolveStream(song: song, source: source, credential: refreshed, requestID: requestID, retried: true)
            }
            guard error == .authFailed else { throw error }
            await registry.invalidateSession(for: source)
            try ensureCurrent(requestID, store: store)
            return try await resolveStream(song: song, source: source, credential: credential, requestID: requestID, retried: true)
        }
    }

    // MARK: 歌词

    func loadMedleyLyrics(song: Song, requestID: UUID) {
        guard let store, let source = store.sourcesStore.source(id: song.sourceID) else { return }
        loadLyrics(song: song, source: source,
                   credential: TVCredentialStore.credential(for: source, bundle: store.credentialBundle),
                   requestID: requestID)
    }

    func refreshTransferredLyrics(song: Song, source: MusicSource, requestID: UUID) {
        guard TVLocalTransferSource.isOwned(source) else { return }
        loadLyrics(song: song, source: source, credential: nil, requestID: requestID)
    }

    /// 加载歌词:先本地缓存(随快照同步下来的 / 之前抓过的),再按源能力读取服务端歌词
    /// 或源内 `.lrc` sidecar。`lyricsFileName` 指向源里的歌词文件(NAS 是 `.lrc`
    /// 真实路径,云盘是 item ID),复用 stream resolver 解出下载地址即可。
    func useKaraokeLyrics(from original: Song?, requestID: UUID?) {
        karaokeLyricsSource = nil
        guard let original, let store, let playingID = store.currentSongID,
              let requestID,
              let source = store.sourcesStore.source(id: original.sourceID) else { return }
        karaokeLyricsSource = (original, playingID)
        loadLyrics(song: original, source: source,
                   credential: TVCredentialStore.credential(for: source, bundle: store.credentialBundle),
                   requestID: requestID)
    }

    func chapterTranscript(for song: Song) async -> [LyricLine] {
        if let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id), !cached.isEmpty { return cached }
        if PodcastPlaybackSong.isEpisode(song) { return await PodcastTranscriptLoader.lines(for: song) }
        guard let store, let source = store.sourcesStore.source(id: song.sourceID) else { return [] }
        let credential = TVCredentialStore.credential(for: source, bundle: store.credentialBundle)
        var lines: [LyricLine] = []
        switch TVLyricsLoadingPolicy.strategy(for: source.type) {
        case .fnMusicService:
            if let text = try? await store.fnMusicClient(for: source.id)?.preferredLyrics(trackPath: song.filePath) {
                lines = LyricsContentParser.parse(text)
            }
        case .subsonicServer:
            lines = await readSubsonicServerLyrics(for: song.filePath, source: source, credential: credential).lines
        case .daoLiYuService, .songloftService, .synologyAudioStationService, .mediaServer, .audiobookshelfService:
            lines = await TVSourceAssetReader.shared.lyrics(path: song.filePath, source: source, credential: credential).lines
        case .sourceFile:
            var paths = [Self.storedLyricsReference(of: song), Self.guessedLyricsPath(for: song, source: source, credential: credential)].compactMap { $0 }
            if song.isCueTrack {
                switch await locateCueTrackLyrics(for: song, source: source, store: store) {
                case .found(let path): paths = [path]
                case .notFound: paths = []
                case .unavailable: break
                }
            }
            for path in paths where lines.isEmpty {
                lines = (try? await readSourceLyrics(at: path, for: song, source: source, credential: credential,
                                                     requestID: nil, store: store)) ?? []
            }
        }
        guard !Task.isCancelled, store.sourcesStore.source(id: source.id) == source else { return [] }
        if lines.isEmpty { lines = await TVEmbeddedLyricsProbe.fallback(for: song, store: store) ?? [] }
        if !lines.isEmpty { _ = await MetadataAssetStore.shared.cacheLyrics(lines, forSongID: song.id, force: false) }
        return lines
    }

    private func loadLyrics(song: Song, source: MusicSource,
                            credential: SourceCredential?, requestID: UUID) {
        if let borrowed = karaokeLyricsSource, let store,
           store.currentSongID == borrowed.playingID, song.id != borrowed.song.id,
           let source = store.sourcesStore.source(id: borrowed.song.sourceID) {
            loadLyrics(song: borrowed.song, source: source,
                       credential: TVCredentialStore.credential(for: source, bundle: store.credentialBundle),
                       requestID: requestID)
            return
        }
        let destinationID = karaokeLyricsSource.flatMap {
            $0.song.id == song.id && $0.playingID == store?.currentSongID ? $0.playingID : nil
        } ?? song.id
        lyricsTask?.cancel()
        let sourceLyricsTask = Task { [weak self, weak store, song, source, credential] in
            guard let self, let store,
                  self.isCurrent(requestID, store: store) else { return }
            let songID = song.id
            if let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: songID), !cached.isEmpty {
                guard self.isCurrent(requestID, store: store) else { return }
                applyLoadedLyrics(cached, duration: song.duration, forSongID: destinationID, store: store)
                switch TVLyricsLoadingPolicy.strategy(for: source.type) {
                case .sourceFile:
                    await self.recheckSourceLyricsDocument(
                        song: song,
                        source: source,
                        credential: credential,
                        cached: cached,
                        requestID: requestID,
                        destinationID: destinationID,
                        store: store
                    )
                case .subsonicServer:
                    await self.recheckSubsonicLyrics(song: song, source: source, credential: credential,
                                                     cached: cached, requestID: requestID, destinationID: destinationID, store: store)
                default:
                    break
                }
                return
            }
            guard self.isCurrent(requestID, store: store) else { return }

            switch TVLyricsLoadingPolicy.strategy(for: source.type) {
            case .fnMusicService:
                guard let client = store.fnMusicClient(for: source.id) else { return }
                do {
                    guard let text = try await client.preferredLyrics(trackPath: song.filePath),
                          !text.isEmpty else { return }
                    try self.ensureCurrent(requestID, store: store)
                    try await self.cacheAndApplyServerLyrics(
                        .content(text),
                        song: song,
                        requestID: requestID,
                        store: store,
                        destinationID: destinationID,
                        logSource: "Feiniu Music"
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard self.isCurrent(requestID, store: store) else { return }
                    plog("🎬 TV Feiniu Music lyrics fetch failed '\(song.title)': \(error)")
                }
                return
            case .daoLiYuService, .songloftService, .synologyAudioStationService, .mediaServer, .audiobookshelfService:
                let result = await TVSourceAssetReader.shared.lyrics(
                    path: song.filePath, source: source, credential: credential
                )
                guard self.isCurrent(requestID, store: store) else { return }
                try? await self.cacheAndApplyServerLyrics(
                    result, song: song, requestID: requestID, store: store,
                    destinationID: destinationID, logSource: source.type.displayName
                )
                return
            case .subsonicServer:
                let result = await self.readSubsonicServerLyrics(
                    for: song.filePath,
                    source: source,
                    credential: credential
                )
                guard self.isCurrent(requestID, store: store) else { return }
                switch result {
                case .content, .document:
                    do {
                        try await self.cacheAndApplyServerLyrics(
                            result,
                            song: song,
                            requestID: requestID,
                            store: store,
                            destinationID: destinationID,
                            logSource: source.type.displayName,
                            documentSource: .server(source.type.rawValue)
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        guard self.isCurrent(requestID, store: store) else { return }
                        plog("🎬 TV Subsonic lyrics apply failed '\(song.title)': \(error)")
                    }
                case .absent:
                    break
                case .unavailable:
                    plog("🎬 TV Subsonic lyrics unavailable for '\(song.title)'")
                }
                return
            case .sourceFile:
                break
            }

            // 歌词文件路径:① song.lyricsFileName 指向的源内 .lrc(.json 是本机缓存名,已查过);
            // ② 协议直连源(SMB/NFS/FTP)按音频路径推同名 .lrc —— 即便扫描时没记录歌词,播放时
            //    也能就地从 NAS 同目录读到。这次运行里按时间轴挑过别的那份时先读挑中的。
            // CUE 分轨另算:旧扫描、手机快照里的分轨行没记下自己的歌词文件(或记的是整轨
            // 同名那份),这时列一次目录按曲目找;列得出目录就不再盲猜 `<整轨>.lrc`。
            let storedReference = Self.storedLyricsReference(of: song)
            let guessedPath = Self.guessedLyricsPath(for: song, source: source, credential: credential)
            var lrcPaths: [String] = []
            if song.isCueTrack,
               !CueTrackLyricsSidecarPolicy.referencesTrackDocument(
                storedReference,
                audioPath: song.filePath
               ) {
                let lookup = await self.locateCueTrackLyrics(for: song, source: source, store: store)
                guard self.isCurrent(requestID, store: store) else { return }
                switch lookup {
                case .found(let path):
                    lrcPaths = [path]
                case .notFound:
                    lrcPaths = []
                case .unavailable:
                    lrcPaths = [storedReference ?? guessedPath].compactMap { $0 }
                }
            } else {
                let picked = song.isCueTrack ? nil : Self.automaticallyPickedLyricsPath(for: song, source: source)
                lrcPaths = [picked, storedReference ?? guessedPath].compactMap { $0 }
                if lrcPaths.count == 2, lrcPaths[0] == lrcPaths[1] { lrcPaths.removeLast() }
            }
            var lines: [LyricLine] = []
            var linesPath: String?
            for lrcPath in lrcPaths where lines.isEmpty {
                do {
                    lines = try await self.readSourceLyrics(at: lrcPath, for: song, source: source,
                                                            credential: credential, requestID: requestID, store: store)
                    try self.ensureCurrent(requestID, store: store)
                    if !lines.isEmpty { linesPath = lrcPath }
                } catch is CancellationError {
                    return
                } catch {
                    guard self.isCurrent(requestID, store: store) else { return }
                    plog("🎬 TV source-lyrics fetch failed '\(song.title)': \(error)")
                }
            }
            // 源里没有歌词文件、或读不出内容:先用扫描时单独存下的内嵌歌词,再交给在线兜底。
            guard let linesPath, !lines.isEmpty else {
                await self.applyEmbeddedFallbackLyrics(
                    song: song, requestID: requestID, destinationID: destinationID, store: store
                )
                return
            }
            _ = await MetadataAssetStore.shared.cacheLyrics(lines, forSongID: songID, force: false)
            guard self.isCurrent(requestID, store: store) else { return }
            applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
            plog("🎬 TV source-lyrics loaded \(lines.count) lines for '\(song.title)'")
            // 歌词已经上屏;同一首歌旁边还有别的歌词文件时,在后面比一次时间轴。
            await self.compareSourceLyricsDocuments(
                song: song,
                shown: lines,
                shownPath: linesPath,
                source: source,
                credential: credential,
                requestID: requestID,
                destinationID: destinationID,
                store: store
            )
        }
        // 在线歌词兜底:独立的一步,接在上面缓存 / 服务端 / 源内歌词文件的读取之后,
        // 不改那几条分支。那一段跑完、这首仍在播、屏幕上还没有歌词,才按刮削设置去
        // 在线歌词源问一次。
        lyricsTask = Task { [weak self, weak store, song, source] in
            await withTaskCancellationHandler {
                await sourceLyricsTask.value
            } onCancel: {
                sourceLyricsTask.cancel()
            }
            guard let self, let store else { return }
            await self.loadOnlineLyricsFallback(
                song: song,
                source: source,
                requestID: requestID,
                destinationID: destinationID,
                store: store
            )
        }
    }

    /// 源里、服务端都没有歌词时的在线兜底(与 iOS 的 Tier4 同一道闸门,见
    /// `TVMetadataScrapeService.automaticOnlineLyrics`)。取到的歌词写进缓存,下次直接命中。
    private func loadOnlineLyricsFallback(
        song: Song,
        source: MusicSource,
        requestID: UUID,
        destinationID: String,
        store: TVStore
    ) async {
        guard isCurrent(requestID, store: store),
              store.currentSongID == destinationID,
              store.lyrics.isEmpty else { return }
        guard var lines = await store.metadataScraper.automaticOnlineLyrics(for: song, source: source),
              isCurrent(requestID, store: store),
              store.lyrics.isEmpty else { return }
        if let damaged = lossilyDecodedServerLyrics, damaged.songID == song.id {
            lossilyDecodedServerLyrics = nil
            // 逐行对得上: 留服务端那份的时间轴, 配上验证过的原文。
            if let restored = LossyDecodedLyricsRepair.restored(damaged.lines, using: lines),
               await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                restored,
                forSongID: song.id,
                expectedFingerprint: LyricsDocumentFingerprint(lines: lines),
                force: false
               ) {
                guard isCurrent(requestID, store: store), store.lyrics.isEmpty else { return }
                lines = restored
                plog("🎬 TV restored lossily decoded server lyrics for '\(song.title)' from online lyrics")
            }
        }
        applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
        plog("🎬 TV online-lyrics fallback loaded \(lines.count) lines for '\(song.title)'")
    }

    // MARK: 歌旁边的歌词文件与内嵌歌词(#208)

    /// 歌上记的源内歌词文件引用;`.json` 是本机缓存名,不算。
    nonisolated private static func storedLyricsReference(of song: Song) -> String? {
        song.lyricsFileName.flatMap { reference in
            !reference.isEmpty && !reference.hasSuffix(".json") ? reference : nil
        }
    }

    /// 协议直连源按音频路径推的同名 `.lrc`。
    nonisolated private static func guessedLyricsPath(
        for song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) -> String? {
        guard makeDirectReader(source: source, song: song, credential: credential) != nil else { return nil }
        let ns = song.filePath as NSString
        return ns.pathExtension.isEmpty ? nil : ns.deletingPathExtension + ".lrc"
    }

    /// 这次运行里按时间轴精度挑中的那份歌词文件(`LyricsDocumentPinStore`)在源里的路径。
    /// 只有路径按「/」分层的源能由文件名拼出路径。
    nonisolated private static func automaticallyPickedLyricsPath(for song: Song, source: MusicSource) -> String? {
        guard let name = LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id),
              TVFolderRescanPolicy.supports(source.type),
              let directory = TVFolderRescanPolicy.directory(containingFilePath: song.filePath, levelsAbove: 0) else {
            return nil
        }
        return directory == "/" ? "/" + name : directory + "/" + name
    }

    /// 歌所在目录里的文件(给挑歌词文件、确认歌词文件还在用),只在歌词已经上屏之后的
    /// 后台步骤里列。同一目录五分钟内复用上一次的清单;列不了(源不支持、连不上)为 nil。
    private func lyricsDirectoryFiles(for song: Song, source: MusicSource, store: TVStore) async -> [TVDirEntry]? {
        guard TVFolderRescanPolicy.supports(source.type),
              let directory = TVFolderRescanPolicy.directory(containingFilePath: song.filePath, levelsAbove: 0) else {
            return nil
        }
        let key = source.id + "\u{1F}" + directory
        if let cached = lyricsDirectoryListing, cached.key == key,
           Date().timeIntervalSince(cached.listedAt) < 300 {
            return cached.files
        }
        guard let lister = store.makeLister(for: source) else { return nil }
        do {
            let files = try await lister.list(directory).filter { !$0.isDir }
            lyricsDirectoryListing = LyricsDirectoryListing(key: key, files: files, listedAt: Date())
            return files
        } catch {
            plog("🎬 TV lyrics directory listing failed '\(song.title)': \(error)")
            return nil
        }
    }

    /// 缓存命中后在后台到源里核对歌词文件:缓存还不是逐字的时读歌词文件,按
    /// `EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(cached:with:link:)` 换上(歌指着那份
    /// 文件时不比缓存粗就换,早先存下的逐行内嵌歌词也换得掉),核对完按歌上的歌词引用记下,
    /// 引用不变就不再核对;这首歌存着内嵌歌词时每次启动看歌词文件还在不在,删掉了就换回内嵌歌词。
    /// 用户自己改过的歌词不动。
    private func recheckSourceLyricsDocument(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        cached: [LyricLine],
        requestID: UUID,
        destinationID: String,
        store: TVStore
    ) async {
        guard !song.isCueTrack, !song.isStreamDescriptor,
              cached.first?.documentIsLocalOverride != true else { return }
        let reference = song.lyricsFileName ?? ""
        let checkedReference = await MetadataAssetStore.shared.sourceRecheckReference(forSongID: song.id)
        let rechecksTiming = checkedReference != reference && EmbeddedLyricsPrecedencePolicy.shouldRecheckSourceDocument(cached: cached)
        let rechecksLRC = EmbeddedLyricsPrecedencePolicy.rechecksLRCCompanion(reference: reference, cached: cached)
        let embedded = await MetadataAssetStore.shared.embeddedFallbackLyrics(forSongID: song.id)
        guard rechecksTiming || rechecksLRC || embedded != nil,
              sourceLyricsRecheckedSongIDs.insert(song.id).inserted else { return }
        // 连不上、没读完就换了歌、缓存正被别处改写都不算核对过,下次播放再核对。
        var settled = false
        defer {
            if !settled { sourceLyricsRecheckedSongIDs.remove(song.id) }
        }
        let cachedFingerprint = LyricsDocumentFingerprint(lines: cached)
        do {
            var documentPath: String?
            var rechecksCompanion = false
            if let files = await lyricsDirectoryFiles(for: song, source: source, store: store) {
                try ensureCurrent(requestID, store: store)
                let names = files.map(\.name)
                let baseName = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                let documents = LyricsSidecarSelectionPolicy.documents(baseName: baseName, names: names)
                guard !documents.isEmpty else {
                    // 目录里已经没有这首的歌词文件:换回内嵌歌词。
                    await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                    settled = true
                    guard let embedded,
                          LyricsDocumentFingerprint(lines: embedded) != cachedFingerprint,
                          await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                            embedded,
                            forSongID: song.id,
                            expectedFingerprint: cachedFingerprint,
                            force: true
                          ) else { return }
                    try ensureCurrent(requestID, store: store)
                    applyLoadedLyrics(embedded, duration: song.duration, forSongID: destinationID, store: store)
                    plog("🎬 TV lyrics file gone for '\(song.title)'; back to embedded lyrics")
                    return
                }
                let pinned = LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id)
                switch LyricsSidecarSelectionPolicy.select(.current(pinned: pinned), baseName: baseName, names: names) {
                case .item(let index): documentPath = files[index].path
                case .conflict, .none: documentPath = documents.first.map { files[$0].path }
                }
                if rechecksLRC, let documentPath {
                    let name = (documentPath as NSString).lastPathComponent
                    rechecksCompanion = LyricsSidecarSelectionPolicy.translationTrack(
                        forPrimary: name, baseName: baseName, names: names
                    ) != nil || cached.contains { $0.manualTranslation?.source == .bilingualLRC }
                }
            } else {
                documentPath = Self.automaticallyPickedLyricsPath(for: song, source: source)
                    ?? Self.storedLyricsReference(of: song)
                    ?? Self.guessedLyricsPath(for: song, source: source, credential: credential)
            }
            guard rechecksTiming || rechecksCompanion, let documentPath else {
                settled = true
                return
            }
            let lines = try await readSourceLyrics(at: documentPath, for: song, source: source, credential: credential,
                                                   requestID: requestID, store: store)
            guard !lines.isEmpty else { return }
            let link = EmbeddedLyricsPrecedencePolicy.sourceDocumentLink(
                reference: Self.storedLyricsReference(of: song),
                isPinned: LyricsDocumentPinStore.shared.pinnedFileName(forSongID: song.id) != nil
            )
            let shown: [LyricLine]
            if EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(cached: cached, with: lines, link: link) {
                guard await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                    lines,
                    forSongID: song.id,
                    expectedFingerprint: cachedFingerprint,
                    force: false
                ) else {
                    // 缓存没被别处换掉却没写进去,是有意留着的(用户自己写的译文等),不必再核对。
                    if await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
                        .map(LyricsDocumentFingerprint.init(lines:)) == cachedFingerprint {
                        await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                        settled = true
                    }
                    return
                }
                await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                settled = true
                try ensureCurrent(requestID, store: store)
                applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
                plog("🎬 TV source-lyrics recheck replaced cache for '\(song.title)' lines=\(lines.count)")
                shown = lines
            } else {
                await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                settled = true
                // 缓存就是这份文件时,再看旁边有没有时间轴更细的另一份。
                guard EmbeddedLyricsPrecedencePolicy.sameDocument(cached, lines) else { return }
                shown = cached
            }
            await compareSourceLyricsDocuments(
                song: song,
                shown: shown,
                shownPath: documentPath,
                source: source,
                credential: credential,
                requestID: requestID,
                destinationID: destinationID,
                store: store
            )
        } catch {
            plog("🎬 TV source-lyrics recheck skipped '\(song.title)': \(error)")
        }
    }

    /// 刚从源里读出、已经上屏的歌词还不是逐字的,而这首歌旁边不止一份歌词文件:每首每次
    /// 启动比一次各份的时间轴(逐字 > 逐行 > 没有时间轴),挑中的记进 `LyricsDocumentPinStore`;
    /// 比屏幕上的细就换掉缓存、换上屏幕。
    private func compareSourceLyricsDocuments(
        song: Song,
        shown: [LyricLine],
        shownPath: String,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID,
        destinationID: String,
        store: TVStore
    ) async {
        guard !song.isCueTrack, !song.isStreamDescriptor,
              LyricsTimingLevel(lines: shown) < .word,
              !LyricsDocumentPinStore.shared.hasEvaluatedAutomaticPick(forSongID: song.id),
              let files = await lyricsDirectoryFiles(for: song, source: source, store: store),
              isCurrent(requestID, store: store) else { return }
        let names = files.map(\.name)
        let baseName = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let documents = LyricsSidecarSelectionPolicy.documents(baseName: baseName, names: names)
        guard documents.count > 1 else {
            LyricsDocumentPinStore.shared.setAutomaticPick(nil, forSongID: song.id)
            return
        }
        var levels = [LyricsTimingLevel?](repeating: nil, count: names.count)
        var parsed: [Int: [LyricLine]] = [:]
        for index in documents.prefix(Self.maximumComparedLyricsDocuments) {
            guard isCurrent(requestID, store: store) else { return }
            let file = files[index]
            if file.path == shownPath {
                levels[index] = LyricsTimingLevel(lines: shown)
                parsed[index] = shown
                continue
            }
            guard file.size <= Int64(Self.maximumLyricsDocumentBytes) else { continue }
            guard let lines = try? await readSourceLyrics(at: file.path, for: song, source: source, credential: credential,
                                                          requestID: requestID, store: store),
                  !lines.isEmpty else { continue }
            levels[index] = LyricsTimingLevel(lines: lines)
            parsed[index] = lines
        }
        guard isCurrent(requestID, store: store) else { return }
        let preferred = LyricsSidecarSelectionPolicy.timingPreferredDocument(
            baseName: baseName, names: names, levels: levels
        )
        LyricsDocumentPinStore.shared.setAutomaticPick(preferred.map { names[$0] }, forSongID: song.id)
        guard let preferred, let lines = parsed[preferred],
              EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(cached: shown, with: lines),
              await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                lines,
                forSongID: song.id,
                expectedFingerprint: LyricsDocumentFingerprint(lines: shown),
                force: false
              ),
              isCurrent(requestID, store: store) else { return }
        applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
        plog("🎬 TV lyrics '\(song.title)' switched to \(names[preferred]) (finer timing)")
    }

    /// 源里的歌词文件不在或读不出:用文件里的内嵌歌词(扫描时存下的副本,不在就现读一次),在在线兜底之前。
    private func applyEmbeddedFallbackLyrics(
        song: Song,
        requestID: UUID,
        destinationID: String,
        store: TVStore
    ) async {
        guard let lines = await TVEmbeddedLyricsProbe.fallback(for: song, store: store),
              isCurrent(requestID, store: store) else { return }
        _ = await MetadataAssetStore.shared.cacheLyrics(lines, forSongID: song.id, force: false)
        guard isCurrent(requestID, store: store) else { return }
        applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
        plog("🎬 TV embedded fallback lyrics loaded \(lines.count) lines for '\(song.title)'")
    }

    private struct LyricsDirectoryListing {
        let key: String
        let files: [TVDirEntry]
        let listedAt: Date
    }

    private struct CueTrackLyricsDirectory {
        let key: String
        let index: SidecarDirectoryIndex<TVDirEntry>
        let cueSheetCount: Int
        let tracks: [CueTrackLyricsSidecarPolicy.Track]
        let listedAt: Date
    }

    private enum CueTrackLyricsLookup {
        case found(String)
        /// 目录列出来了,这一轨既没有分轨歌词,整轨也没有同名歌词。
        case notFound
        /// 列不了目录(ID 寻址的网盘、源不支持或连不上),调用方照旧处理。
        case unavailable
    }

    /// 在分轨所在目录里按 `CueTrackLyricsSidecarPolicy` 找这一轨的歌词;没有分轨
    /// 歌词时退回整轨同名的那份。曲目表取自资料库里同一整轨、同一张 CUE 的各轨。
    private func locateCueTrackLyrics(
        for song: Song,
        source: MusicSource,
        store: TVStore
    ) async -> CueTrackLyricsLookup {
        guard !source.type.usesOpaqueDirectoryIdentifiers,
              let trackNumber = song.trackNumber else { return .unavailable }
        let directory = TVScanPipelinePolicy.normalizedPath(
            (song.filePath as NSString).deletingLastPathComponent
        )
        let key = [source.id, song.filePath, song.cueSheetPath ?? ""].joined(separator: "\u{1F}")
        let listing: CueTrackLyricsDirectory
        if let cached = cueTrackLyricsDirectory,
           cached.key == key,
           Date().timeIntervalSince(cached.listedAt) < 300 {
            listing = cached
        } else {
            guard let lister = store.makeLister(for: source) else { return .unavailable }
            let entries: [TVDirEntry]
            do {
                entries = try await lister.list(directory)
            } catch {
                plog("🎬 TV CUE lyrics directory listing failed '\(song.title)': \(error)")
                return .unavailable
            }
            let cueSheetCount = entries.filter { entry in
                !entry.isDir && PrimuseConstants.supportedCueSheetExtensions.contains(
                    (entry.name as NSString).pathExtension.lowercased()
                )
            }.count
            // 同一个音频文件上的各轨:目录可读时按 (源, 路径) 查,否则照旧在整库里找。
            let siblingCandidates = await store.songsSharingFile(with: song)
            listing = CueTrackLyricsDirectory(
                key: key,
                index: SidecarDirectoryIndex(entries),
                cueSheetCount: cueSheetCount,
                tracks: Self.cueSiblingTracks(of: song, in: siblingCandidates),
                listedAt: Date()
            )
            cueTrackLyricsDirectory = listing
        }

        let audioBasename = ((song.filePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension
        let cueBasename = song.cueSheetPath.map {
            (($0 as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        let assigned = listing.index.cueTrackLyrics(
            tracks: listing.tracks,
            audioBasename: audioBasename,
            cueBasename: cueBasename,
            cueImageCount: max(listing.cueSheetCount, 1)
        )
        if let document = assigned[trackNumber] {
            plog("🎬 TV CUE track lyrics '\(song.title)' → \(document.name)")
            return .found(document.path)
        }
        if let album = listing.index.sameNameLyrics(basename: audioBasename) {
            return .found(album.path)
        }
        return .notFound
    }

    /// 与这一轨同一整轨、同一张 CUE 的所有分轨(含它自己),给文件名匹配用。
    nonisolated private static func cueSiblingTracks(
        of song: Song,
        in songs: [Song]
    ) -> [CueTrackLyricsSidecarPolicy.Track] {
        var siblings = songs.filter { candidate in
            candidate.isCueTrack
                && candidate.sourceID == song.sourceID
                && candidate.filePath == song.filePath
                && candidate.cueSheetPath == song.cueSheetPath
        }
        if !siblings.contains(where: { $0.id == song.id }) { siblings.append(song) }
        return siblings.compactMap { sibling in
            guard let number = sibling.trackNumber else { return nil }
            return CueTrackLyricsSidecarPolicy.Track(
                number: number,
                title: sibling.title,
                performer: sibling.artistName
            )
        }
    }

    private func cacheAndApplyServerLyrics(
        _ response: ServerLyricsReadResult,
        song: Song,
        requestID: UUID,
        store: TVStore,
        destinationID: String,
        logSource: String,
        documentSource: LyricsDocumentSource? = nil
    ) async throws {
        let parsed = response.lines
        guard !parsed.isEmpty else { return }
        guard let usable = LossyDecodedLyricsRepair.usableDocument(parsed) else {
            lossilyDecodedServerLyrics = (song.id, parsed)
            plog("🎬 TV \(logSource) lyrics for '\(song.title)' are lossily decoded upstream; waiting for online lyrics")
            return
        }
        let lines = documentSource?.stamped(usable) ?? usable
        let wrote = await MetadataAssetStore.shared.cacheLyrics(
            lines,
            forSongID: song.id,
            force: false
        )
        try ensureCurrent(requestID, store: store)
        if wrote {
            applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
            plog("🎬 TV \(logSource) lyrics loaded \(lines.count) lines for '\(song.title)'")
        } else if let preserved = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id),
                  !preserved.isEmpty {
            try ensureCurrent(requestID, store: store)
            applyLoadedLyrics(preserved, duration: song.duration, forSongID: destinationID, store: store)
        }
    }

    private func recheckSubsonicLyrics(
        song: Song, source: MusicSource, credential: SourceCredential?, cached: [LyricLine],
        requestID: UUID, destinationID: String, store: TVStore
    ) async {
        guard cached.first?.documentIsLocalOverride != true,
              LyricsDocumentSource.of(cached).map({ $0.kind == .server }) ?? true else { return }
        let fingerprint = LyricsDocumentFingerprint(lines: cached)
        let result = await serverLyricsRefresh.refresh(
            key: .init(sourceID: source.id, songID: song.id), currentDocument: cached, trigger: .automatic,
            fetch: {
                let response = await self.readSubsonicServerLyrics(for: song.filePath, source: source, credential: credential)
                switch response {
                case .content, .document:
                    guard let usable = LossyDecodedLyricsRepair.usableDocument(response.lines, references: [cached]) else { return nil }
                    return LyricsDocumentSource.server(source.type.rawValue).stamped(usable)
                case .absent: return nil
                case .unavailable: throw URLError(.cannotLoadFromNetwork)
                }
            },
            replace: { lines in
                await MetadataAssetStore.shared.replaceLyricsIfUnchanged(lines, forSongID: song.id, expectedFingerprint: fingerprint,
                                                                       force: false, preservingSelection: true, origin: .sourceDocument)
            }
        )
        guard isCurrent(requestID, store: store), case .updated(let lines) = result else { return }
        applyLoadedLyrics(lines, duration: song.duration, forSongID: destinationID, store: store)
    }

    private func readSubsonicServerLyrics(
        for path: String,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> SubsonicLyricsReadResult {
        let runtime = SourceConnectionRuntime.shared
        let candidates = await runtime.connectionAttemptCandidates(for: source)
        if candidates.isEmpty {
            guard source.connectionConfiguration == nil else { return .unavailable }
            return await SubsonicLyricsClient(session: Self.lyricsSession).readLyrics(
                forSongPath: path,
                source: source,
                credential: credential
            )
        }

        for candidate in candidates {
            guard !Task.isCancelled else { return .unavailable }
            guard let routedSource = await source.reachableConnectionSource(for: candidate) else { continue }
            let result = await SubsonicLyricsClient(session: Self.lyricsSession).readLyrics(
                forSongPath: path,
                source: routedSource,
                credential: credential
            )
            switch result {
            case .content, .document, .absent:
                await runtime.record(candidate.kind, for: source.id)
                return result
            case .unavailable:
                continue
            }
        }
        return .unavailable
    }

    private func readSourceLyrics(at path: String, for song: Song, source: MusicSource,
                                  credential: SourceCredential?, requestID: UUID?, store: TVStore) async throws -> [LyricLine] {
        var document = song
        document.filePath = path
        let name = (path as NSString).lastPathComponent
        document.lyricsFileName = name
        guard let text = try await fetchLyricText(song: document, source: source, credential: credential,
                                                  requestID: requestID) else { return [] }
        let lines = LyricsParser.parseDocument(text, fileName: name)
        guard !lines.isEmpty, LyricsSidecarSelectionPolicy.chineseLRCName(forPrimary: name) != nil,
              let files = await lyricsDirectoryFiles(for: song, source: source, store: store),
              let index = LyricsSidecarSelectionPolicy.translationTrack(forPrimary: name,
                    baseName: (name as NSString).deletingPathExtension, names: files.map(\.name)) else { return lines }
        document.filePath = files[index].path
        document.lyricsFileName = files[index].name
        let translated = try? await fetchLyricText(song: document, source: source, credential: credential, requestID: requestID)
        try Task.checkCancellation()
        if let requestID { try ensureCurrent(requestID, store: store) }
        guard let translated else { return lines }
        return LyricsTranslationTrackPolicy.merging(primary: lines, translation: LyricsParser.parse(translated),
                                                   companionFileName: files[index].name) ?? lines
    }

    /// 取歌词文本:协议直连源用 reader 直读小文件;HTTP/云盘走 StreamResolver 解 URL 下载。
    private func fetchLyricText(song: Song, source: MusicSource,
                                credential: SourceCredential?, requestID: UUID?) async throws -> String? {
        guard let store else { throw CancellationError() }
        func checkRequest() throws {
            try Task.checkCancellation()
            if let requestID { try ensureCurrent(requestID, store: store) }
        }
        if let reader = Self.makeDirectReader(source: source, song: song, credential: credential) {
            do {
                let size = try await reader.contentLength()
                try checkRequest()
                guard size > 0, size < Int64(Self.maximumLyricsDocumentBytes) else {
                    await reader.close()
                    return nil
                }
                let data = try await reader.read(offset: 0, length: size)
                try checkRequest()
                await reader.close()
                return LyricsParser.decodeText(data, label: song.lyricsFileName ?? song.title)
            } catch {
                await reader.close()
                throw error
            }
        }
        let resolved = try await StreamResolverRegistry.shared.resolve(for: song, source: source, credential: credential)
        try checkRequest()
        var req = URLRequest(url: resolved.url)
        for (k, v) in resolved.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await StreamResolverHTTPTransport.data(
            for: req,
            session: Self.lyricsSession,
            maximumBytes: Self.maximumLyricsDocumentBytes,
            redirectMode: source.type == .fnMusic ? .fnMusic : .safe
        )
        try checkRequest()
        // 文件已经不在(404 等)时服务器回的是错误页,不能当歌词解析。
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw StreamResolveError.badServerResponse(http.statusCode)
        }
        return LyricsParser.decodeText(data, label: song.lyricsFileName ?? song.title)
    }

    /// Shows loaded lyrics and starts the offline translation for them.
    private func applyLoadedLyrics(
        _ lines: [LyricLine],
        duration: TimeInterval,
        forSongID songID: String,
        store: TVStore
    ) {
        let presentation = TVLyricsTranslationController.presentation(lines, songID: songID)
        store.applyLyrics(
            Self.toTVLyrics(presentation.lines, duration: duration),
            forSongID: songID
        )
        TVLyricsTranslationController.shared.lyricsDidLoad(lines, forSongID: songID, store: store, presentation: presentation)
        TVLyricsRomanizationController.shared.lyricsDidLoad(presentation.lines, forSongID: songID)
    }

    nonisolated static func toTVLyrics(
        _ lines: [LyricLine],
        duration _: TimeInterval
    ) -> [TVLyricLine] {
        // 与 iPhone 读歌词缓存时一样:对唱两人时间重叠时各自仍是一行(同时在唱由
        // `LyricConcurrentVoicePolicy` 判定),旧版本并进 background 的那种拆回来;只有写在一句里的和声留在 background。
        let separated = LyricVoiceTimelinePolicy.separatingLegacyOverlapGroups(in: lines)
        let documentWritingDirection = LyricWritingDirectionPolicy.resolve(in: separated)
        return separated.map { line in
            toTVLyricLine(line, documentWritingDirection: documentWritingDirection)
        }
    }

    nonisolated private static func toTVLyricLine(
        _ line: LyricLine,
        documentWritingDirection: LyricWritingDirection
    ) -> TVLyricLine {
        let companionItems = LyricCompanionTextPolicy.items(for: line, translatedText: nil)
        let validatedRomanizationSyllables = companionItems
            .first { $0.kind == .romanization }?
            .syllables ?? []
        let translationText = line.manualTranslation?.text ?? ""
        let trimmedTranslation = translationText.trimmingCharacters(in: .whitespacesAndNewlines)
        let validatedTranslationSyllables = companionItems
            .first { $0.kind == .translation && $0.text == trimmedTranslation }?
            .syllables ?? []
        return TVLyricLine(id: line.id, time: line.timestamp, text: line.text, isSynchronized: line.isSynchronized,
                        // start/end 是相对歌曲起点的绝对时间戳；保留间隔才能避免静音期继续扫光。
                        syllables: (line.syllables ?? []).map {
                            TVSyllable(w: $0.text, start: $0.start, end: $0.end, endTiming: $0.endTiming)
                        },
                        translation: translationText,
                        translationSyllables: validatedTranslationSyllables.map {
                            TVSyllable(w: $0.text, start: $0.start, end: $0.end, endTiming: $0.endTiming)
                        },
                        romanization: line.romanization ?? "",
                        romanizationSyllables: validatedRomanizationSyllables.map {
                            TVSyllable(w: $0.text, start: $0.start, end: $0.end, endTiming: $0.endTiming)
                        },
                        writingDirection: LyricWritingDirectionPolicy.resolvePresentationDirection(
                            for: line, documentFallback: documentWritingDirection
                        ),
                        voice: line.voice,
                        background: (line.background ?? []).map {
                            toTVLyricLine($0, documentWritingDirection: documentWritingDirection)
                        },
                        endTimestamp: line.endTimestamp)
    }

    /// 取 .lrc / WAV 探测 / 整文件下载共用的 session:接受私网自签证书,且在百度网盘跨域 302 重定向时保留 UA/Referer。
    private static let lyricsSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: TVPlaybackMediaSessionDelegate(), delegateQueue: nil)
    }()

    private func isCurrent(_ requestID: UUID, store: TVStore) -> Bool {
        store.isCurrentPlaybackRequest(requestID, isCancelled: Task.isCancelled)
    }

    private func ensureCurrent(_ requestID: UUID, store: TVStore) throws {
        guard isCurrent(requestID, store: store) else { throw CancellationError() }
    }

    /// 共享令牌刷新途中会话被作废（凭据改了、退出登录）时，网盘解析器抛
    /// userAuthenticationRequired 而不是拿旧凭据重试；手工构造的 URLError 系统只给
    /// 「NSURLErrorDomain 错误 -1013」，换成要重新登录的说法。其余错误保留原文。
    /// 解析器把 123 云盘「本月下载流量已用完」(download_info 回 5113)和别的拿不到链接一样
    /// 报成 `cannotBuildURL`。用与手机同一份连接器再要一次链接:确实是流量用完就说清原因,
    /// 并记下是哪个源,电视端据此跳过这个来源的歌。
    private func resolveFailureIssue(
        _ error: StreamResolveError,
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID
    ) async -> TVPlaybackIssue {
        if error == .cannotBuildURL,
           let message = await Self.downloadQuotaMessage(song: song, source: source, credential: credential) {
            downloadQuotaFailure = DownloadQuotaFailure(
                requestID: requestID,
                sourceID: source.id,
                serviceName: source.type.displayName,
                message: message
            )
            return .failed(message)
        }
        return issue(for: error, source: source)
    }

    /// 只要链接、按一个字节读:流量没用完时也几乎不占流量。
    private nonisolated static func downloadQuotaMessage(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> String? {
        guard source.type == .pan123,
              let connector = TVCloudConnectorFactory.makeConnector(source: source) as? Pan123Source else {
            return nil
        }
        await TVCloudConnectorFactory.seedKeychainIfNeeded(
            sourceID: source.id, type: source.type, credential: credential
        )
        do {
            _ = try await connector.fetchRange(path: song.filePath, offset: 0, length: 1)
        } catch let error as CloudDriveError {
            if case .downloadQuotaExceeded = error {
                plog("⛔️ TV play: \(source.type.rawValue) download quota exhausted for source \(source.id.prefix(8))")
                return error.localizedDescription
            }
        } catch {}
        return nil
    }

    private static func failureText(_ error: Error) -> String {
        if (error as? URLError)?.code == .userAuthenticationRequired {
            return PMString("ext.tv.playback.authFailed")
        }
        // Say plainly that the source could not be reached instead of the
        // system's wording for each transport error.
        if let failure = TVRemoteFailureText.failure(for: error) {
            return TVRemoteFailureText.message(for: failure)
        }
        return error.localizedDescription
    }

    private func issue(for error: StreamResolveError, source: MusicSource) -> TVPlaybackIssue {
        if error == .needs2FA { return .needsTwoFactor(source.id) }
        return issue(for: error, sourceName: source.name)
    }

    private func issue(for error: StreamResolveError, sourceName: String) -> TVPlaybackIssue {
        switch error {
        case .unsupportedSourceType(let type): return .unsupported(type.displayName)
        case .missingCredential: return .missingCredential(sourceName)
        case .needs2FA: return .failed(PMString("ext.tv.source.error.needs2FA"))
        case .authFailed: return .failed(PMString("ext.tv.playback.authFailed"))
        case .badServerResponse(let code): return .failed(PMString("ext.tv.playback.httpError", code))
        case .cannotBuildURL: return .failed(PMString("ext.tv.playback.cannotBuildURL"))
        case .relayUnavailable:
            return .failed(PMString("ext.tv.playback.relayUnavailable"))
        }
    }
}
private final class TVPlaybackMediaSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrust.disposition(for: challenge)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await TVServerTrust.disposition(for: challenge)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if let current = task.currentRequest ?? task.originalRequest,
           current.value(forHTTPHeaderField: "User-Agent") == BaiduPanStreamResolver.userAgent {
            let redirectCount = Int(task.taskDescription ?? "0") ?? 0
            guard redirectCount < BaiduPanStreamResolver.maximumRedirects,
                  let redirected = BaiduPanStreamResolver.redirectedRequest(from: current, response: response, newRequest: request) else {
                completionHandler(nil); return
            }
            task.taskDescription = String(redirectCount + 1)
            completionHandler(redirected)
            return
        }
        completionHandler(SourceCustomHeaderStore.shared.normalizing(request, redirectedFrom: response.url))
    }
}

private struct TVDecodedDownloadResult: @unchecked Sendable {
    let url: URL
    let response: URLResponse
}

private final class TVOfflineFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
#endif
