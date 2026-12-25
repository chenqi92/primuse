#if os(tvOS)
import CoreGraphics
import Foundation
import Observation
import PrimuseKit

/// Apple TV 播放页背景图：模糊封面、专辑封底（电视能直接读文件的音乐源）、扫码直传带来的
/// 「我的图片」。和 iPhone 同一套设置与轮播规则；读盘、取图、缩放、模糊都在后台，新图
/// 准备好才换上。
@MainActor
@Observable
final class TVPlayerBackdropResolver {
    static let shared = TVPlayerBackdropResolver()

    struct Frame {
        let id: String
        let source: PlayerBackdropSource
        let image: CGImage
        let softened: CGImage?
        /// 后台估出的亮度（0…1）：保护渐变按它调，深色外观下亮图再压一层黑。
        let luminance: Double?
    }

    struct Request: Equatable {
        var source: PlayerBackdropSource
        var rotation: PlayerBackdropRotation
        var step: Int
        var songID: String?
        /// 模糊封面找图用的歌曲与专辑信息，没有在播的歌时是 nil。
        var cover: TVPlayerCoverArtwork.Input?
        var customImageIDs: [String]
    }

    private(set) var frame: Frame?
    private(set) var rotation = PlayerBackdropRotationState()

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadingKey: String? {
        didSet {
            guard loadingKey != oldValue else { return }
            loadingSince = loadingKey == nil ? nil : ProcessInfo.processInfo.systemUptime
        }
    }
    /// 这次准备是什么时候开始的，定时轮播据此决定要不要等它（`PlayerBackdropTimerPolicy`）。
    @ObservationIgnored private var loadingSince: TimeInterval?
    @ObservationIgnored private var failedKeys: [String: Date] = [:]

    private nonisolated static let maxPixel = PlayerBackdropPixelPolicy.televisionPixel

    func observeSong(_ songID: String?, rotation mode: PlayerBackdropRotation) {
        // 同一首歌再报一次时原地改也会通知观察者；变了才写回（同 iOS 的 PlayerBackdropResolver）。
        var next = rotation
        _ = next.observeSong(songID, rotation: mode)
        if next != rotation { rotation = next }
    }

    /// 定时轮播到点。下一张还在准备就先不换，免得把正在取的那张作废（同 iOS）。
    func advanceTimer(rotation mode: PlayerBackdropRotation) {
        let preparing = loadingSince.map { ProcessInfo.processInfo.systemUptime - $0 }
        guard PlayerBackdropTimerPolicy.shouldAdvance(preparingFor: preparing) else { return }
        _ = rotation.timerFired(rotation: mode)
    }

    func update(_ request: Request, store: TVStore) {
        if let frame, frame.source != request.source { self.frame = nil }
        switch request.source {
        // 色场与流动色彩由视图绘制，不需要加载背景图片。
        case .coverAmbient, .liquid, .visualizer:
            cancelLoading()
            frame = nil
        case .customImages:
            guard let index = rotation.index(count: request.customImageIDs.count, rotation: request.rotation) else {
                clear()
                return
            }
            let id = request.customImageIDs[index]
            let maxPixel = Self.maxPixel
            show(key: "custom|\(id)", source: .customImages) {
                guard let url = PlayerBackdropImageStore.fileURL(id: id) else { return nil }
                return PlayerBackdropImaging.decodedImage(url: url, maxPixel: maxPixel)
            }
        case .coverBlur:
            guard let cover = request.cover else {
                clear()
                return
            }
            show(key: cover.blurKey, source: .coverBlur) { [weak store] in
                guard let store,
                      let data = await TVPlayerCoverArtwork.data(for: cover, store: store),
                      !Task.isCancelled,
                      let image = PlayerBackdropImaging.decodedImage(
                        data: data, maxPixel: PlayerBackdropPixelPolicy.blurSourcePixel
                      ) else { return nil }
                return PlayerBackdropImaging.blurredBackdrop(from: image)
            }
        case .albumBack:
            guard let songID = request.songID, let song = store.library.song(id: songID) else {
                clear()
                return
            }
            let listingKey = "back-list|\(TVAlbumBackArtwork.directoryKey(for: song))"
            guard loadingKey != listingKey else { return }
            cancelLoading()
            loadingKey = listingKey
            loadTask = Task { [weak self] in
                let files = await TVAlbumBackArtwork.files(for: song, store: store)
                guard let self, !Task.isCancelled, self.loadingKey == listingKey else { return }
                self.loadingKey = nil
                self.showAlbumBack(files: files ?? [], song: song, request: request, store: store)
            }
        }
    }

    /// 这首歌的封面刚存进来（电视自己读到标签、扫码直传带来封面）：模糊封面还没铺上就再找一次，
    /// 不等一分钟的失败冷却。播放页大封面收到同一条通知也会重新取图。
    func artworkDidCache(_ note: Notification, request: Request, store: TVStore) {
        guard request.source == .coverBlur, frame == nil, loadingKey == nil,
              let cover = request.cover, cover.concerns(note) else { return }
        failedKeys[cover.blurKey] = nil
        update(request, store: store)
    }

    func albumCacheDidChange(request: Request, store: TVStore) {
        guard request.source == .albumBack else { return }
        failedKeys.removeAll()
        cancelLoading()
        update(request, store: store)
    }

    private func clear() {
        cancelLoading()
        frame = nil
    }

    private func showAlbumBack(files: [TVAlbumBackArtwork.File], song: Song, request: Request, store: TVStore) {
        guard let index = rotation.index(count: files.count, rotation: request.rotation) else {
            clear()
            return
        }
        let file = files[index]
        show(
            key: TVAlbumBackArtwork.memoryKey(sourceID: song.sourceID, file: file),
            source: .albumBack,
            load: TVAlbumBackArtwork.loader(file: file, sourceID: song.sourceID, store: store)
        )
    }

    private func show(
        key: String,
        source: PlayerBackdropSource,
        load: @escaping @Sendable () async -> CGImage?
    ) {
        if frame?.id == key {
            if loadingKey != nil, loadingKey != key { cancelLoading() }
            return
        }
        if let cached = PlayerBackdropMemoryCache.shared.entry(forKey: key) {
            let softKey = TVLyricsBackdrop.softKey(source: source, id: key)
            let soft = softKey.flatMap { PlayerBackdropMemoryCache.shared.image(forKey: $0) }
            if let luminance = cached.luminance, softKey == nil || soft != nil {
                cancelLoading()
                frame = Frame(id: key, source: source, image: cached.image, softened: soft, luminance: luminance)
                return
            }
            // 专辑墙可能只缓存了原图。先在后台补齐亮度和歌词底图，再整层溶解。
            let image = cached.image
            startLoading(key: key, source: source) { image }
            return
        }
        if let failedAt = failedKeys[key] {
            guard Date().timeIntervalSince(failedAt) > 60 else {
                clear()
                return
            }
            failedKeys[key] = nil
        }
        startLoading(key: key, source: source, load: load)
    }

    private func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
        loadingKey = nil
    }
}

extension TVPlayerBackdropResolver {
    /// Drops failure memoization and (when playback is not active) clears the decoded frame
    /// so background memory trim and memory-pressure events reclaim backdrop bitmaps.
    func releaseMemoryCaches(keepingActiveFrame: Bool) {
        failedKeys.removeAll(keepingCapacity: false)
        if !keepingActiveFrame {
            clear()
        }
    }

    /// Clears failure memoization and active album-back frames when a source is deleted or cleared.
    func invalidateForSources(_ sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        failedKeys = failedKeys.filter { key, _ in
            !sourceIDs.contains { id in key.contains("|\(id)|") || key.hasPrefix("back|\(id)|") }
        }
        if let frame, frame.source == .albumBack,
           sourceIDs.contains(where: { frame.id.hasPrefix("back|\($0)|") }) {
            clear()
        }
    }

    /// 后台取图（读盘、取图、缩放、模糊）并估亮度，两样一起存进内存缓存，好了再换上。
    /// 估亮度只把图画进 16×16 的小图取 70 分位，不重新解码。
    private func startLoading(
        key: String,
        source: PlayerBackdropSource,
        load: @escaping @Sendable () async -> CGImage?
    ) {
        guard loadingKey != key else { return }
        cancelLoading()
        loadingKey = key
        loadTask = Task { [weak self] in
            let softKey = TVLyricsBackdrop.softKey(source: source, id: key)
            let resolved: (image: CGImage, soft: CGImage?, luminance: Double)? = await Task.detached(priority: .userInitiated) {
                guard let image = await load() else { return nil }
                let soft = softKey.flatMap { cacheKey in
                    PlayerBackdropMemoryCache.shared.image(forKey: cacheKey)
                        ?? PlayerBackdropImaging.softenedBackdrop(from: image)
                }
                return (image, soft, PlayerBackdropImaging.estimatedLuminance(of: image))
            }.value
            guard let self, !Task.isCancelled, self.loadingKey == key else { return }
            self.loadingKey = nil
            if let resolved {
                PlayerBackdropMemoryCache.shared.insert(resolved.image, luminance: resolved.luminance, forKey: key)
                if let softKey, let soft = resolved.soft {
                    PlayerBackdropMemoryCache.shared.insert(soft, forKey: softKey)
                }
                self.frame = Frame(id: key, source: source, image: resolved.image,
                                   softened: resolved.soft, luminance: resolved.luminance)
            } else {
                self.failedKeys[key] = Date()
                self.frame = nil
            }
        }
    }
}

/// 播放页「模糊封面」虚化哪张图：和播放页大封面（`TVArtworkView`）同一个先后——专辑换过的封面、
/// 歌曲自己的封面、专辑封面缓存，最后按艺人和专辑名在线找。只认歌曲自己的封面时，封面只存在
/// 专辑一级的歌（手机扫的曲库、在线补到的封面）播放页有封面，背景却什么也不铺。
@MainActor
enum TVPlayerCoverArtwork {
    struct Input: Equatable, Sendable {
        var songID: String
        var coverRef: String?
        var albumID: String
        var artist: String
        var album: String
        var albumArtwork: LibraryArtworkOverrideResolution

        /// 背景图的身份：换了封面引用或专辑换了封面都算另一张。
        var blurKey: String {
            let override: String
            switch albumArtwork {
            case .automatic: override = ""
            case .selectedSong(let id): override = "song:\(id)"
            case .uploaded(let id): override = "upload:\(id)"
            }
            return "blur|\(songID)|\(coverRef ?? "")|\(albumID)|\(override)"
        }

        /// 封面缓存通知是不是这首歌、这张专辑的（判法同 `TVArtworkView`）。
        func concerns(_ note: Notification) -> Bool {
            if note.userInfo?["all"] as? Bool == true { return true }
            var songIDs: Set<String> = [songID]
            if case .selectedSong(let id) = albumArtwork { songIDs.insert(id) }
            if let id = note.object as? String, songIDs.contains(id) { return true }
            if let id = note.userInfo?["songID"] as? String, songIDs.contains(id) { return true }
            if let ids = note.userInfo?["songIDs"] as? [String], !songIDs.isDisjoint(with: ids) { return true }
            let tokens = note.userInfo?["tokens"] as? [String] ?? []
            if !albumID.isEmpty, tokens.contains(albumID) { return true }
            if let coverRef, !coverRef.isEmpty, tokens.contains(coverRef) { return true }
            if case .uploaded(let id) = albumArtwork, tokens.contains(id) { return true }
            return false
        }
    }

    static func input(songID: String?, store: TVStore) -> Input? {
        guard let songID, !songID.isEmpty else { return nil }
        let nowPlaying = store.nowPlaying
        let matchesNowPlaying = nowPlaying.songID == songID
        let albumID = matchesNowPlaying ? nowPlaying.albumID : ""
        return Input(
            songID: songID,
            coverRef: matchesNowPlaying
                ? nowPlaying.coverRef
                : store.library.song(id: songID)?.coverArtFileName,
            albumID: albumID,
            artist: matchesNowPlaying ? nowPlaying.artist : "",
            album: matchesNowPlaying ? nowPlaying.album : "",
            albumArtwork: albumID.isEmpty
                ? .automatic
                : store.library.artworkPresentation(
                    for: LibraryArtworkOwner(kind: .album, id: albumID)
                ).resolution
        )
    }

    static func data(for input: Input, store: TVStore) async -> Data? {
        switch input.albumArtwork {
        case .uploaded(let contentID):
            if let data = await MetadataAssetStore.tvCustomArtworkData(contentID: contentID) { return data }
        case .selectedSong(let selectedSongID):
            if let song = store.library.song(id: selectedSongID),
               let data = await store.songArtworkData(songID: song.id, coverRef: song.coverArtFileName) {
                return data
            }
        case .automatic:
            break
        }
        if let data = await store.songArtworkData(songID: input.songID, coverRef: input.coverRef) {
            return data
        }
        return await TVAlbumCoverFallbackPolicy.resolveAfterSongCoverMiss(
            coverKey: input.albumID, artist: input.artist, album: input.album
        )
    }
}

/// 专辑文件夹里的封底图(back / rear / inside 开头,见 `AlbumBackArtworkPolicy`):播放页「专辑封底」
/// 背景和专辑页共用查找规则；默认读取整组预缓存，关闭预缓存时按张加载。
@MainActor
enum TVAlbumBackArtwork {
    struct File: Sendable {
        let path: String
        let size: Int64
        let modified: Date?
        var providerID: String? = nil
        var revision: String? = nil
        var localURL: URL? = nil

        var cacheKey: String {
            "\(path)|\(size)|\(modified?.timeIntervalSinceReferenceDate ?? 0)|\(providerID ?? "")|\(revision ?? "")|\(localURL?.lastPathComponent ?? "")"
        }
    }

    private nonisolated static let maximumBytes: Int64 = 40 * 1024 * 1024
    private nonisolated static let maxPixel = PlayerBackdropPixelPolicy.televisionPixel
    private static var listings: [String: [File]] = [:]

    static func clearMemoryCaches() {
        listings.removeAll(keepingCapacity: false)
    }

    static func invalidate(sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        listings = listings.filter { key, _ in
            !sourceIDs.contains { key.hasPrefix($0 + "|") }
        }
    }

    static func directoryKey(for song: Song) -> String {
        "\(song.sourceID)|\((song.filePath as NSString).deletingLastPathComponent)"
    }

    /// 这首歌的文件夹列过了:封底文件(可能是空的);还没列过是 nil。
    static func cachedFiles(for song: Song) -> [File]? {
        listings[directoryKey(for: song)]
    }

    /// 内存缓存里这张图的键,也是播放页背景换图时认图的身份。
    static func memoryKey(sourceID: String, file: File) -> String {
        "back|\(sourceID)|\(file.cacheKey)"
    }

    /// 列歌所在文件夹（分碟子文件夹再看上一层）找封底。只做电视能按路径列目录、又能直接
    /// 读文件的源；列失败返回 nil（下次再试），真没有返回空。
    static func files(for song: Song, store: TVStore, prefetch: Bool = true) async -> [File]? {
        if TVAlbumBackdropCache.shared.isEnabled {
            if prefetch { return await TVAlbumBackdropCache.shared.files(for: song, store: store) }
            if let files = await TVAlbumBackdropCache.shared.cachedFiles(for: song) { return files }
        }
        if let cached = cachedFiles(for: song) { return cached }
        guard let source = store.sourcesStore.source(id: song.sourceID),
              source.isEnabled, !source.isDeleted,
              TVFolderRescanPolicy.supports(source.type),
              TVMetadataReaderPool.canRead(source),
              let lister = store.makeLister(for: source),
              let directory = TVFolderRescanPolicy.directory(containingFilePath: song.filePath, levelsAbove: 0)
        else { return [] }
        let key = directoryKey(for: song)
        do {
            for candidate in AlbumBackArtworkPolicy.searchDirectories(forSongDirectory: directory) {
                try Task.checkCancellation()
                let entries = try await lister.list(candidate).filter { !$0.isDir }
                let order = AlbumBackArtworkPolicy.orderedCandidateIndices(names: entries.map(\.name))
                guard !order.isEmpty else { continue }
                let files = order.map {
                    File(path: entries[$0].path, size: entries[$0].size, modified: entries[$0].modifiedDate,
                         providerID: entries[$0].providerID, revision: entries[$0].revision)
                }
                listings[key] = files
                return files
            }
            listings[key] = []
            return []
        } catch {
            if !(error is CancellationError) {
                plog("🖼 TV album back lookup failed source=\(source.type.rawValue): \(error.localizedDescription)")
            }
            return nil
        }
    }

    /// 读这张封底:先看磁盘缓存,没有再从音乐源读原图、缩好存盘。在后台跑。
    static func loader(file: File, sourceID: String, store: TVStore, preservingAlpha: Bool = false) -> @Sendable () async -> CGImage? {
        let maxPixel = Self.maxPixel
        let source = store.sourcesStore.source(id: sourceID)
        let bundle = store.credentialBundle
        return {
            if let localURL = file.localURL {
                return PlayerBackdropImaging.decodedImage(url: localURL, maxPixel: maxPixel)
            }
            let format = preservingAlpha ? "disc-alpha-v1|" : ""
            let diskKey = "\(format)\(sourceID)|\(file.cacheKey)|\(maxPixel)"
            let cachedURL = PlayerBackdropAlbumBackCache.fileURL(forKey: diskKey, preservingAlpha: preservingAlpha)
            if let cached = PlayerBackdropImaging.decodedImage(url: cachedURL, maxPixel: maxPixel) {
                return cached
            }
            guard let source, file.size <= Self.maximumBytes else { return nil }
            // 凭据要查几次钥匙串(同步跨进程调用):缓存没命中、真要读文件时才在这里(后台)读。
            let credential = TVCredentialStore.credential(for: source, bundle: bundle)
            let pool = TVMetadataReaderPool(source: source, credential: credential)
            defer { Task { await pool.closeAll() } }
            do {
                var length = file.size
                if length <= 0 { length = try await pool.contentLength(path: file.path, size: 0) }
                guard length > 0, length <= Self.maximumBytes else { return nil }
                let data = try await pool.read(path: file.path, size: length, offset: 0, length: length)
                guard !Task.isCancelled else { return nil }
                let encoded = preservingAlpha
                    ? PlayerBackdropImaging.downscaledPNG(from: data, maxPixel: maxPixel)
                    : PlayerBackdropImaging.downscaledJPEG(from: data, maxPixel: maxPixel)
                guard let encoded else {
                    return nil
                }
                PlayerBackdropAlbumBackCache.store(encoded, forKey: diskKey, preservingAlpha: preservingAlpha)
                return PlayerBackdropImaging.decodedImage(data: encoded, maxPixel: maxPixel)
            } catch {
                plog("🖼 TV album back read failed: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// 专辑页背景:这张专辑第一首歌所在文件夹的第一张封底,轻轻模糊过(见
    /// `PlayerBackdropImaging.softenedBackdrop`)。没有封底、源列不了目录或读失败都是 nil。
    static func softenedFirstImage(forAlbumSongID songID: String, store: TVStore) async -> (id: String, image: CGImage)? {
        guard let song = store.library.song(id: songID),
              let file = await files(for: song, store: store, prefetch: false)?.first,
              !Task.isCancelled else { return nil }
        let key = memoryKey(sourceID: song.sourceID, file: file)
        let softKey = "soft|" + key
        if let cached = PlayerBackdropMemoryCache.shared.image(forKey: softKey) { return (softKey, cached) }
        let original = PlayerBackdropMemoryCache.shared.image(forKey: key)
        let load = loader(file: file, sourceID: song.sourceID, store: store)
        let softened = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            // `??` 的右边不能是 async,分开写。
            var image = original
            if image == nil { image = await load() }
            guard let image else { return nil }
            return PlayerBackdropImaging.softenedBackdrop(from: image)
        }.value
        guard let softened, !Task.isCancelled else { return nil }
        PlayerBackdropMemoryCache.shared.insert(softened, forKey: softKey)
        return (softKey, softened)
    }
}

@MainActor
@Observable
final class TVAlbumBackdropCache {

    private(set) var isEnabled = UserDefaults.standard.object(forKey: "tv.backdropCache.enabled") as? Bool ?? true
    var automaticRefresh = UserDefaults.standard.object(forKey: "tv.backdropCache.automatic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticRefresh, forKey: "tv.backdropCache.automatic") }
    }
    private(set) var revision = 0
    private(set) var syncing = Set<String>()
    private(set) var failures = Set<String>()
    private(set) var usage: [AlbumBackdropCache.Usage] = []
    private(set) var isManagingCollections = false
    @ObservationIgnored private var tasks: [String: Task<AlbumBackdropCache.Snapshot?, Never>] = [:]
    @ObservationIgnored private var taskIDs: [String: UUID] = [:]
    @ObservationIgnored private var lastAttempts: [String: Date] = [:]
    @ObservationIgnored private var cleared = Set<String>()
    @ObservationIgnored private var selectedDirectory: String?
    @ObservationIgnored private var prefetchDirectory: String?
}

extension TVAlbumBackdropCache {
    static let shared = TVAlbumBackdropCache()
    static let disk = AlbumBackdropCache(directory: FileManager.default.urls(
        for: .cachesDirectory, in: .userDomainMask
    )[0].appendingPathComponent("Primuse/AlbumBackdropCollections", isDirectory: true))

    func setEnabled(_ enabled: Bool) async {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "tv.backdropCache.enabled")
        if !enabled { await cancelPendingRefreshes() }
        revision += 1
    }

    private func cancelPendingRefreshes() async {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        taskIDs.removeAll()
        syncing.removeAll()
        lastAttempts.removeAll()
        await Self.disk.cancelSynchronizations()
    }

    func refreshCurrentAlbum(store: TVStore) async {
        guard let songID = store.currentSongID, let song = store.library.song(id: songID) else { return }
        await refreshCollections([collection(for: song)], store: store)
    }

    func refreshAllCached(store: TVStore) async {
        await reloadUsage()
        await refreshCollections(usage.map { $0.snapshot.collection }, store: store)
    }

    func refreshCollections(_ collections: [AlbumBackdropCache.Collection], store: TVStore) async {
        guard !isManagingCollections, !collections.isEmpty else { return }
        isManagingCollections = true
        defer {
            isManagingCollections = false
            revision += 1
        }
        await cancelPendingRefreshes()
        for collection in collections {
            guard !Task.isCancelled else { return }
            let prefix = collection.sourceID + "|"
            guard collection.id.hasPrefix(prefix) else { failures.insert(collection.id); continue }
            let directory = String(collection.id.dropFirst(prefix.count))
            guard directory.hasPrefix("/") else { failures.insert(collection.id); continue }
            await refresh(collection: collection, directory: directory, store: store, force: true)
        }
    }

    func clearAll() async {
        guard !isManagingCollections else { return }
        isManagingCollections = true
        defer {
            isManagingCollections = false
            revision += 1
        }
        await cancelPendingRefreshes()
        await reloadUsage()
        var keys = Set(usage.map(\.id))
        if let prefetchDirectory { keys.insert(prefetchDirectory) }
        for key in keys { await clearCollection(key) }
    }

    func clearCollections(forSourceIDs sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        let matchingTaskKeys = tasks.keys.filter { key in sourceIDs.contains { key.hasPrefix($0 + "|") } }
        for key in matchingTaskKeys {
            tasks.removeValue(forKey: key)?.cancel()
            taskIDs[key] = nil
            syncing.remove(key)
        }
        lastAttempts = lastAttempts.filter { key, _ in !sourceIDs.contains { key.hasPrefix($0 + "|") } }
        await reloadUsage()
        let matchingKeys = usage.map(\.id).filter { key in sourceIDs.contains { key.hasPrefix($0 + "|") } }
        for key in matchingKeys {
            await clearCollection(key)
        }
    }

    private func collection(for song: Song) -> AlbumBackdropCache.Collection {
        let directory = (song.filePath as NSString).deletingLastPathComponent
        return AlbumBackdropCache.Collection(
            id: TVAlbumBackArtwork.directoryKey(for: song), sourceID: song.sourceID, songID: song.id,
            title: song.albumTitle ?? (directory as NSString).lastPathComponent
        )
    }

    func reloadUsage() async {
        usage = await Self.disk.usage()
    }

    func clear(_ key: String) async {
        guard !isManagingCollections else { return }
        isManagingCollections = true
        defer {
            isManagingCollections = false
            revision += 1
        }
        await clearCollection(key)
    }

    private func clearCollection(_ key: String) async {
        cleared.insert(key)
        tasks.removeValue(forKey: key)?.cancel()
        taskIDs[key] = nil
        syncing.remove(key)
        do {
            try await Self.disk.remove(forKey: key)
            failures.remove(key)
            revision += 1
        } catch {
            failures.insert(key)
        }
        await reloadUsage()
    }

    func files(for song: Song, store: TVStore) async -> [TVAlbumBackArtwork.File]? {
        guard !Task.isCancelled else { return nil }
        let key = TVAlbumBackArtwork.directoryKey(for: song)
        if selectedDirectory != key {
            selectedDirectory = key
            cleared.remove(key)
        }
        guard !cleared.contains(key) else { return [] }
        if let snapshot = await Self.disk.snapshot(forKey: key) {
            guard !Task.isCancelled, selectedDirectory == key else { return nil }
            Task {
                guard selectedDirectory == key else { return }
                await refresh(for: song, store: store)
            }
            return await files(snapshot)
        }
        guard let snapshot = await refresh(for: song, store: store) else { return nil }
        return await files(snapshot)
    }

    func cachedFiles(for song: Song) async -> [TVAlbumBackArtwork.File]? {
        let key = TVAlbumBackArtwork.directoryKey(for: song)
        guard !cleared.contains(key) else { return [] }
        guard let snapshot = await Self.disk.snapshot(forKey: key) else { return nil }
        return await files(snapshot)
    }

    @discardableResult
    func refresh(for song: Song, store: TVStore, force: Bool = false) async -> AlbumBackdropCache.Snapshot? {
        let collection = collection(for: song)
        if isManagingCollections && !force { return await Self.disk.snapshot(forKey: collection.id) }
        guard let directory = TVFolderRescanPolicy.directory(containingFilePath: song.filePath, levelsAbove: 0)
        else { return nil }
        return await refresh(collection: collection, directory: directory, store: store, force: force)
    }

    @discardableResult
    private func refresh(
        collection: AlbumBackdropCache.Collection, directory: String, store: TVStore, force: Bool
    ) async -> AlbumBackdropCache.Snapshot? {
        let key = collection.id
        guard (isEnabled || force), !Task.isCancelled else { return nil }
        if prefetchDirectory != key {
            prefetchDirectory = key
            for previous in Array(tasks.keys) where previous != key {
                tasks.removeValue(forKey: previous)?.cancel()
                taskIDs[previous] = nil
                syncing.remove(previous)
                lastAttempts[previous] = nil
                await Self.disk.cancelSynchronization(forKey: previous)
            }
            guard prefetchDirectory == key, !Task.isCancelled else { return nil }
        }
        if force { cleared.remove(key) }
        guard !cleared.contains(key) else { return nil }
        if let task = tasks[key] { return await task.value }
        let id = UUID()
        let task = Task { [weak self] () -> AlbumBackdropCache.Snapshot? in
            guard let self, !Task.isCancelled else { return nil }
            defer {
                if taskIDs[key] == id {
                    tasks[key] = nil
                    taskIDs[key] = nil
                    syncing.remove(key)
                }
            }
            let old = await Self.disk.snapshot(forKey: key)
            if !force {
                if let last = lastAttempts[key], Date().timeIntervalSince(last) < 60 { return old }
                guard await Self.disk.needsRefresh(forKey: key, interval: automaticRefresh ? 86_400 : nil)
                else { return old }
            }
            guard !Task.isCancelled, taskIDs[key] == id,
                  let source = store.sourcesStore.source(id: collection.sourceID), source.isEnabled, !source.isDeleted,
                  TVFolderRescanPolicy.supports(source.type), TVMetadataReaderPool.canRead(source),
                  let lister = store.makeLister(for: source)
            else {
                if force, !Task.isCancelled { failures.insert(key) }
                return old
            }
            lastAttempts[key] = Date()
            syncing.insert(key)
            failures.remove(key)
            let bundle = store.credentialBundle
            do {
                let snapshot = try await Self.disk.synchronize(
                    collection: collection, forceDownload: force,
                    list: {
                        for candidate in AlbumBackArtworkPolicy.searchDirectories(forSongDirectory: directory) {
                            try Task.checkCancellation()
                            let entries = try await lister.list(candidate).filter { !$0.isDir }
                            let indices = AlbumBackArtworkPolicy.orderedCandidateIndices(names: entries.map(\.name))
                            if !indices.isEmpty {
                                return indices.map {
                                    let entry = entries[$0]
                                    return AlbumBackdropCache.Item(path: entry.path, size: entry.size,
                                        modified: entry.modifiedDate, providerID: entry.providerID, revision: entry.revision)
                                }
                            }
                        }
                        return []
                    },
                    download: { item in
                        let download = Task.detached(priority: .utility) {
                            let credential = TVCredentialStore.credential(for: source, bundle: bundle)
                            let pool = TVMetadataReaderPool(source: source, credential: credential)
                            do {
                                var length = item.size
                                if length <= 0 { length = try await pool.contentLength(path: item.path, size: 0) }
                                guard length > 0, length <= 40 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                                let data = try await pool.read(path: item.path, size: length, offset: 0, length: length)
                                await pool.closeAll()
                                try Task.checkCancellation()
                                guard let image = PlayerBackdropImaging.downscaledJPEG(
                                    from: data, maxPixel: PlayerBackdropPixelPolicy.televisionPixel
                                ) else { throw CocoaError(.fileReadCorruptFile) }
                                return image
                            } catch {
                                await pool.closeAll()
                                throw error
                            }
                        }
                        return try await withTaskCancellationHandler {
                            try await download.value
                        } onCancel: {
                            download.cancel()
                        }
                    }
                )
                guard !Task.isCancelled, taskIDs[key] == id else { return nil }
                revision += 1
                await reloadUsage()
                return snapshot
            } catch {
                if !Task.isCancelled, taskIDs[key] == id { failures.insert(key) }
                return old
            }
        }
        taskIDs[key] = id
        tasks[key] = task
        return await task.value
    }

    private func files(_ snapshot: AlbumBackdropCache.Snapshot) async -> [TVAlbumBackArtwork.File] {
        var files: [TVAlbumBackArtwork.File] = []
        for entry in snapshot.entries {
            guard let url = await Self.disk.fileURL(for: entry, collectionKey: snapshot.id) else { continue }
            files.append(TVAlbumBackArtwork.File(
                path: entry.item.path, size: entry.item.size, modified: entry.item.modified,
                providerID: entry.item.providerID, revision: entry.item.revision, localURL: url
            ))
        }
        return files
    }
}

/// 一首歌所在专辑文件夹里的图片(歌在分碟子文件夹里时连上一层一起列):盘面图和专辑页「编辑封面」
/// 都从这里取。列过的文件夹记在内存里(列失败不记,下次再试)。
@MainActor
enum TVAlbumFolderPictures {
    struct Listing: Sendable {
        var songFolder: [TVDirEntry]
        /// 歌在分碟子文件夹里时上一层的图片;否则 nil。
        var albumFolder: [TVDirEntry]?
        var songFolderName: String?

        static let empty = Listing(songFolder: [], albumFolder: nil, songFolderName: nil)

        var all: [TVDirEntry] { songFolder + (albumFolder ?? []) }
    }

    private nonisolated static let maximumBytes: Int64 = 40 * 1024 * 1024
    private static var listings: [String: Listing] = [:]

    static func clearMemoryCaches() {
        listings.removeAll(keepingCapacity: false)
    }

    static func invalidate(sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        listings = listings.filter { key, _ in
            !sourceIDs.contains { key.hasPrefix($0 + "|") }
        }
    }

    /// 这首歌的文件夹里的图片;源列不了目录时为空,列失败为 nil。
    static func listing(for song: Song, store: TVStore) async -> Listing? {
        let key = TVAlbumBackArtwork.directoryKey(for: song)
        if let cached = listings[key] { return cached }
        guard let source = store.sourcesStore.source(id: song.sourceID),
              source.isEnabled, !source.isDeleted,
              TVFolderRescanPolicy.supports(source.type),
              TVMetadataReaderPool.canRead(source),
              let lister = store.makeLister(for: source),
              let directory = TVFolderRescanPolicy.directory(containingFilePath: song.filePath, levelsAbove: 0)
        else { return .empty }
        do {
            let own = try await lister.list(directory).filter(isPicture)
            var album: [TVDirEntry]?
            if let parent = DiscFolderPolicy.parentDirectory(ofDiscFolder: directory) {
                album = try await lister.list(parent).filter(isPicture)
            }
            let listing = Listing(
                songFolder: own,
                albumFolder: album,
                songFolderName: (directory as NSString).lastPathComponent
            )
            listings[key] = listing
            return listing
        } catch {
            if !(error is CancellationError) {
                plog("🖼 TV album folder pictures lookup failed source=\(source.type.rawValue): \(error.localizedDescription)")
            }
            return nil
        }
    }

    static func file(_ entry: TVDirEntry) -> TVAlbumBackArtwork.File {
        TVAlbumBackArtwork.File(path: entry.path, size: entry.size, modified: entry.modifiedDate,
                                providerID: entry.providerID, revision: entry.revision)
    }

    /// 原图的字节,给「编辑封面」存成专辑封面用。在后台读。
    static func originalData(of entry: TVDirEntry, sourceID: String, store: TVStore) async -> Data? {
        guard let source = store.sourcesStore.source(id: sourceID) else { return nil }
        let bundle = store.credentialBundle
        let maximumBytes = Self.maximumBytes
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let credential = TVCredentialStore.credential(for: source, bundle: bundle)
            let pool = TVMetadataReaderPool(source: source, credential: credential)
            defer { Task { await pool.closeAll() } }
            do {
                var length = entry.size
                if length <= 0 { length = try await pool.contentLength(path: entry.path, size: 0) }
                guard length > 0, length <= maximumBytes else { return nil }
                return try await pool.read(path: entry.path, size: length, offset: 0, length: length)
            } catch {
                plog("🖼 TV album folder picture read failed: \(error.localizedDescription)")
                return nil
            }
        }.value
    }

    private static func isPicture(_ entry: TVDirEntry) -> Bool {
        !entry.isDir
            && PrimuseConstants.supportedCoverExtensions.contains((entry.name as NSString).pathExtension.lowercased())
    }
}

/// 专辑文件夹里的盘面图(`DiscArtworkPolicy`):专辑页、开盒动画里那张盘和全屏黑胶的盘面。
/// 读图、缩图和磁盘缓存与封底共用。
@MainActor
enum TVAlbumDiscArtwork {
    /// 专辑 → 读好的盘面在内存缓存里的键。开盒动画等不及列目录,只用现成的。
    private static var albumFaceKeys: [String: String] = [:]

    static func clearMemoryCaches() {
        albumFaceKeys.removeAll(keepingCapacity: false)
    }

    static func invalidate(sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        albumFaceKeys = albumFaceKeys.filter { _, value in
            !sourceIDs.contains { value.contains("back|\($0)|") }
        }
    }

    static func cachedFace(forAlbumID albumID: String) -> CGImage? {
        albumFaceKeys[albumID].flatMap { PlayerBackdropMemoryCache.shared.image(forKey: $0) }
    }

    /// 这首歌那张碟的盘面图;没有、源列不了目录或读失败都是 nil。
    static func face(for song: Song, store: TVStore) async -> (id: String, image: CGImage)? {
        guard let listing = await TVAlbumFolderPictures.listing(for: song, store: store),
              !Task.isCancelled else { return nil }
        let discNumber = listing.songFolderName.flatMap(DiscFolderPolicy.discNumber(fromFolderName:))
            ?? song.discNumber
        let entry: TVDirEntry?
        switch DiscArtworkPolicy.choose(
            songFolderNames: listing.songFolder.map(\.name),
            albumFolderNames: listing.albumFolder?.map(\.name),
            songFolderName: listing.songFolderName,
            discNumber: discNumber
        ) {
        case .songFolder(let index): entry = listing.songFolder[index]
        case .albumFolder(let index): entry = listing.albumFolder?[index]
        case nil: entry = nil
        }
        guard let entry else { return nil }
        let file = TVAlbumFolderPictures.file(entry)
        let key = "disc-alpha-v1|" + TVAlbumBackArtwork.memoryKey(sourceID: song.sourceID, file: file)
        var image = PlayerBackdropMemoryCache.shared.image(forKey: key)
        if image == nil {
            let load = TVAlbumBackArtwork.loader(file: file, sourceID: song.sourceID, store: store, preservingAlpha: true)
            image = await Task.detached(priority: .userInitiated) { await load() }.value
            guard let image, !Task.isCancelled else { return nil }
            PlayerBackdropMemoryCache.shared.insert(image, forKey: key)
        }
        guard let image else { return nil }
        if let albumID = song.albumID, !albumID.isEmpty { albumFaceKeys[albumID] = key }
        return (key, image)
    }
}
#endif
